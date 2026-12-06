//! The trust gate: what a session's kernel may do while it runs an untrusted
//! task, and what a read-only worker may ever do.
//!
//! A task carries the trust of the event that queued it (`Trust::Untrusted`
//! for anything carrying outside content, and everything such an event
//! causes). The session's host sets [`TaskTrust`] as a task starts and clears
//! it as the task ends; the session's engine is built with a [`TrustGate`]
//! over the same cell as its kernel's `CallPolicy`, so every host request a
//! cell sends and every side-effecting native it calls is asked about first.
//! An owner's task, and the time between tasks (a kernel prewarm, a
//! background command's report), is admitted everywhere. An untrusted task
//! is admitted only for the calls [`classes`] marks as reading the session's
//! working directory or touching the session's own context and todo list, and for the kernel's reports about its own work; every
//! other call, and any request the table does not list, is refused with
//! "refused for an untrusted turn: <call>".
//!
//! A read-only worker (a subagent spawned with
//! [`crate::SubagentReach::ReadOnly`]) has one of two reaches, whatever the
//! trust of the task it runs (an owner's timer fire as much as a webhook's
//! delivery), and never both, so it never holds private data together with
//! a way out: a [`WorkerReach::Local`] worker is admitted the untrusted set
//! and nothing more; a [`WorkerReach::Web`] worker only `web.search`,
//! `web.read` and `web.crawl` of an `http` or `https` URL on one of its
//! domains (any, when it names none), and the kernel's reports, and no file,
//! context or history read. Every other call is refused with "refused for a
//! read-only worker: <call>".
//!
//! A worktree worker ([`WorkerReach::Worktree`]) works in a worktree of its
//! own, its session's directory: it is admitted the local set there and the
//! file writes under it (`fs.write`, `fs.edit`, an `'old`/`'new` edit asked
//! as its `fs.edit`), and `bash` only when the event that started it was
//! trusted ([`WorktreeShell::Allowed`]); no web, MCP, spawning or anything
//! else. A refusal reads "refused for a worktree worker: <call>".

use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, Mutex};

use pa_core::kernel::{CallKind, CallPolicy, CallRefused, NativeFamily, RefusedFor};
use pa_types::event_log::{Cause, Trust};
use serde_json::Value;

use crate::lock;
use crate::session::{WorkerReach, WorktreeShell};

mod classes;
#[cfg(test)]
mod tests;

use classes::{CallClass, HOST_REQUESTS};

/// The trust of the task a session runs now, and the event that caused it:
/// set by its host as a task starts, cleared as it ends, and read by the
/// session's [`TrustGate`], its stream (whose events carry the trust) and
/// whatever its turn publishes for others (whose cause the trigger is).
#[derive(Clone, Default)]
pub(crate) struct TaskTrust(Arc<Mutex<Option<RunningTask>>>);

/// What a running task's events carry: its trust, and its trigger as their
/// cause (so they sit one hop past it in its chain).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct RunningTask {
    pub(crate) trust: Trust,
    pub(crate) cause: Cause,
}

impl TaskTrust {
    /// Sets the running task; `None` once no task runs.
    pub(crate) fn set(&self, task: Option<RunningTask>) {
        *lock(&self.0) = task;
    }

    /// The running task's trust, `Owner` when no task runs.
    pub(crate) fn current(&self) -> Trust {
        lock(&self.0)
            .as_ref()
            .map_or(Trust::Owner, |task| task.trust)
    }

    /// The running task's trigger, as the cause of what it publishes;
    /// `None` when no task runs.
    pub(crate) fn cause(&self) -> Option<Cause> {
        lock(&self.0).as_ref().map(|task| task.cause.clone())
    }
}

/// A session's call policy by the trust of the task it runs.
pub(crate) struct TrustGate {
    trust: GateTrust,
    dir: WorkingDir,
}

/// The trust a gate admits calls by.
enum GateTrust {
    /// The running task's.
    Task(TaskTrust),
    /// Always untrusted, whatever runs: for work no task's trust covers.
    Untrusted,
    /// A read-only worker's, whatever runs: its reach's set, refused as the
    /// worker's.
    ReadOnlyWorker(WorkerReach),
}

impl TrustGate {
    /// The gate of a session working in `cwd` that runs its tasks with
    /// `trust`.
    pub(crate) fn new(trust: TaskTrust, cwd: &Path) -> Self {
        TrustGate {
            trust: GateTrust::Task(trust),
            dir: WorkingDir::new(cwd),
        }
    }

    /// The gate of a session working in `cwd` that admits only what an
    /// untrusted task may do: a revived session's re-run of an interrupted
    /// call, which no longer knows the trust of the task that made it.
    pub(crate) fn untrusted(cwd: &Path) -> Self {
        TrustGate {
            trust: GateTrust::Untrusted,
            dir: WorkingDir::new(cwd),
        }
    }

    /// The gate of a read-only worker of `reach` working in `cwd`: whatever
    /// task it runs, it is admitted only its reach's set, and a refusal names
    /// the worker.
    pub(crate) fn read_only_worker(cwd: &Path, reach: WorkerReach) -> Self {
        TrustGate {
            trust: GateTrust::ReadOnlyWorker(reach),
            dir: WorkingDir::new(cwd),
        }
    }
}

/// A session's working directory: what its untrusted reads, and the folders
/// its kernel watches, stay under.
#[derive(Debug, Clone)]
pub(crate) struct WorkingDir {
    /// As given and lexically normalized.
    cwd: PathBuf,
    /// The same directory with its links resolved.
    real_cwd: PathBuf,
}

impl WorkingDir {
    pub(crate) fn new(cwd: &Path) -> Self {
        let cwd = normalized(cwd);
        WorkingDir {
            real_cwd: pa_types::platform::canonicalize(&cwd).unwrap_or_else(|_| cwd.clone()),
            cwd,
        }
    }

    /// `path`, resolved against the directory, when it is under it: one
    /// that exists followed through its links (and answered so), one that
    /// does not with its `.` and `..` folded away. A path that climbs out,
    /// or links out, is `None`.
    pub(crate) fn under(&self, path: &str) -> Option<PathBuf> {
        let path = normalized(&self.cwd.join(path));
        match pa_types::platform::canonicalize(&path) {
            Ok(real) => real.starts_with(&self.real_cwd).then_some(real),
            Err(_) => path.starts_with(&self.cwd).then_some(path),
        }
    }
}

/// `path` with its `.` and `..` components folded away.
fn normalized(path: &Path) -> PathBuf {
    let mut folded = PathBuf::new();
    for component in path.components() {
        match component {
            Component::ParentDir => {
                folded.pop();
            }
            Component::CurDir => {}
            Component::Prefix(_) | Component::RootDir | Component::Normal(_) => {
                folded.push(component);
            }
        }
    }
    folded
}

/// What a gate that is not an owner's admits.
#[derive(Clone, Copy)]
enum Limit<'a> {
    /// An untrusted task's set, which a local worker has too.
    Local,
    /// A web worker's: the web reads on these domains (none: any).
    Web(&'a [String]),
    /// A worktree worker's: reads and writes under its worktree, and its
    /// shell when the event that started it was trusted.
    Worktree(WorktreeShell),
}

impl CallPolicy for TrustGate {
    fn admit(&self, call: CallKind<'_>) -> Result<(), CallRefused> {
        let (refused_for, limit) = match &self.trust {
            GateTrust::Task(task) => match task.current() {
                Trust::Owner => return Ok(()),
                Trust::Untrusted => (RefusedFor::UntrustedTurn, Limit::Local),
            },
            GateTrust::Untrusted => (RefusedFor::UntrustedTurn, Limit::Local),
            GateTrust::ReadOnlyWorker(WorkerReach::Local) => {
                (RefusedFor::ReadOnlyWorker, Limit::Local)
            }
            GateTrust::ReadOnlyWorker(WorkerReach::Web { domains }) => {
                (RefusedFor::ReadOnlyWorker, Limit::Web(domains))
            }
            GateTrust::ReadOnlyWorker(WorkerReach::Worktree { shell }) => {
                (RefusedFor::WorktreeWorker, Limit::Worktree(*shell))
            }
        };
        let (name, admitted) = match call {
            CallKind::HostRequest { kind, payload } => {
                let class = HOST_REQUESTS
                    .iter()
                    .find(|(listed, _)| *listed == kind)
                    .map_or(CallClass::Privileged, |(_, class)| *class);
                // A path resolves against the session's directory, never the
                // payload's own `cwd`, which must be under it too; one that
                // exists is followed through its links.
                let under_cwd = |path: &str| self.dir.under(path).is_some();
                let named = |key: &str| payload.get(key).and_then(Value::as_str);
                let admitted = match (class, limit) {
                    (CallClass::KernelReport, _)
                    | (CallClass::OwnSession, Limit::Local | Limit::Worktree(_)) => true,
                    // A web worker reads the web, and nothing of the session.
                    (CallClass::Web, Limit::Web(domains)) => {
                        named("url").is_none_or(|url| web_host_admitted(url, domains))
                    }
                    (CallClass::WorkspaceRead, Limit::Local | Limit::Worktree(_)) => {
                        let target = if kind == "fs.read" { "path" } else { "root" };
                        // A glob's pattern is joined to its root: it may not
                        // climb out of it or start anywhere else.
                        // (`..` anywhere, braces included, is refused).
                        let pattern_stays = named("pattern").is_none_or(|pattern| {
                            kind != "fs.glob"
                                || (Path::new(pattern).is_relative() && !pattern.contains(".."))
                        });
                        named(target).is_some_and(under_cwd)
                            && named("cwd").is_none_or(under_cwd)
                            && pattern_stays
                    }
                    // A worktree worker writes only in its worktree.
                    (CallClass::WorkspaceWrite, Limit::Worktree(_)) => {
                        named("path").is_some_and(under_cwd)
                    }
                    (CallClass::OwnSession | CallClass::WorkspaceRead, Limit::Web(_))
                    | (CallClass::WorkspaceWrite, Limit::Local | Limit::Web(_))
                    | (CallClass::Web, Limit::Local | Limit::Worktree(_))
                    | (CallClass::Privileged, _) => false,
                };
                (kind, admitted)
            }
            CallKind::Native { family, name } => {
                // The file tools' own `fs.*` requests are checked with their
                // paths.
                let admitted = match (family, limit) {
                    (NativeFamily::FileRead, Limit::Local | Limit::Worktree(_))
                    | (NativeFamily::FileWrite, Limit::Worktree(_))
                    | (NativeFamily::Bash, Limit::Worktree(WorktreeShell::Allowed)) => true,
                    (NativeFamily::FileRead, Limit::Web(_))
                    | (NativeFamily::FileWrite, Limit::Local | Limit::Web(_))
                    | (
                        NativeFamily::Bash,
                        Limit::Local | Limit::Web(_) | Limit::Worktree(WorktreeShell::Refused),
                    )
                    | (
                        NativeFamily::SymbolIndex
                        | NativeFamily::Worktree
                        | NativeFamily::Hypotheses
                        | NativeFamily::Harness
                        | NativeFamily::Rizin
                        | NativeFamily::Mcp
                        | NativeFamily::CellBudget,
                        _,
                    ) => false,
                };
                (name, admitted)
            }
        };
        if admitted {
            Ok(())
        } else {
            Err(CallRefused {
                call: name.to_string(),
                refused_for,
            })
        }
    }
}

/// Whether a web worker limited to `domains` (none: any) may read `url`: an
/// `http` or `https` URL whose host is one of them or under one.
fn web_host_admitted(url: &str, domains: &[String]) -> bool {
    let Some((scheme, rest)) = url.trim().split_once("://") else {
        return false;
    };
    if !scheme.eq_ignore_ascii_case("http") && !scheme.eq_ignore_ascii_case("https") {
        return false;
    }
    let authority = rest.split(['/', '?', '#']).next().unwrap_or_default();
    let host_port = authority.rsplit('@').next().unwrap_or_default();
    let host = if let Some(bracketed) = host_port.strip_prefix('[') {
        bracketed.split(']').next().unwrap_or_default()
    } else {
        host_port.split(':').next().unwrap_or_default()
    }
    .trim_end_matches('.')
    .to_ascii_lowercase();
    !host.is_empty()
        && (domains.is_empty()
            || domains.iter().any(|domain| {
                let domain = domain.trim().trim_matches('.').to_ascii_lowercase();
                host == domain || host.ends_with(&format!(".{domain}"))
            }))
}
