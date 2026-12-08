use std::collections::{BTreeMap, BTreeSet};

use super::classes::HOST_REQUESTS;
use crate::session::WorkerReach;

#[path = "../../../pa-core/tests/common/host_requests.rs"]
mod host_requests;

/// Every host request pa-core registers has exactly one class in the table,
/// and the table lists nothing pa-core no longer registers: a new request is
/// refused to an untrusted turn until it is classified here. (The natives
/// are classified by an exhaustive match on their family.)
#[test]
fn every_registered_host_request_has_exactly_one_class() {
    let mut listed: BTreeMap<&str, usize> = BTreeMap::new();
    for (kind, _) in HOST_REQUESTS {
        *listed.entry(kind).or_default() += 1;
    }
    let registered = host_requests::registered_host_requests();
    let unclassified: Vec<&String> = registered
        .iter()
        .filter(|kind| !listed.contains_key(kind.as_str()))
        .collect();
    let twice: Vec<&str> = listed
        .iter()
        .filter(|(_, count)| **count > 1)
        .map(|(kind, _)| *kind)
        .collect();
    let stale: BTreeSet<&str> = listed
        .keys()
        .copied()
        .filter(|kind| !registered.contains(*kind))
        .collect();
    assert_eq!(
        (unclassified, twice, stale),
        (Vec::new(), Vec::new(), BTreeSet::new())
    );
}

/// An untrusted gate admits a read under the session's directory and
/// refuses one outside it even while no task runs, where a task's gate
/// admits both (no running task is the owner).
#[test]
fn an_untrusted_gate_admits_only_an_untrusted_tasks_reads() {
    use pa_core::kernel::{CallKind, CallPolicy as _};
    use serde_json::json;

    let dir = tempfile::tempdir().expect("temp dir");
    let inside = json!({ "path": dir.path().join("notes.txt") });
    let outside = json!({ "path": "/etc/hosts" });
    let admits = |gate: &super::TrustGate| {
        [&inside, &outside].map(|payload| {
            gate.admit(CallKind::HostRequest {
                kind: "fs.read",
                payload,
            })
            .is_ok()
        })
    };
    assert_eq!(
        [
            admits(&super::TrustGate::untrusted(dir.path())),
            admits(&super::TrustGate::new(
                super::TaskTrust::default(),
                dir.path()
            )),
        ],
        [[true, false], [true, true]]
    );
}

/// A host request the trust table does not list (none a cell can send, one
/// a native sends itself) is refused to an untrusted task and admitted to
/// an owner's.
#[test]
fn an_unlisted_host_request_is_refused_to_an_untrusted_task() {
    use pa_core::kernel::{CallKind, CallPolicy as _};

    let dir = tempfile::tempdir().expect("temp dir");
    let payload = serde_json::json!({});
    let admits = |gate: &super::TrustGate| {
        gate.admit(CallKind::HostRequest {
            kind: "bed.unlisted",
            payload: &payload,
        })
        .is_ok()
    };
    assert_eq!(
        [
            admits(&super::TrustGate::untrusted(dir.path())),
            admits(&super::TrustGate::new(
                super::TaskTrust::default(),
                dir.path()
            )),
        ],
        [false, true]
    );
}

/// The host requests and native families `gate` admits, a request's `url`
/// on `example.org` and its paths under `dir`.
fn admitted_by(
    gate: &super::TrustGate,
    dir: &std::path::Path,
) -> (Vec<&'static str>, Vec<pa_core::kernel::NativeFamily>) {
    use pa_core::kernel::{CallKind, CallPolicy as _, NativeFamily};

    let payload = serde_json::json!({
        "path": dir.join("notes.txt"),
        "root": dir,
        "url": "https://docs.example.org/page",
    });
    let requests = HOST_REQUESTS
        .iter()
        .map(|(kind, _)| *kind)
        .filter(|kind| {
            gate.admit(CallKind::HostRequest {
                kind,
                payload: &payload,
            })
            .is_ok()
        })
        .collect();
    let natives = [
        NativeFamily::Bash,
        NativeFamily::FileRead,
        NativeFamily::SymbolIndex,
        NativeFamily::FileWrite,
        NativeFamily::Worktree,
        NativeFamily::Hypotheses,
        NativeFamily::Harness,
        NativeFamily::Rizin,
        NativeFamily::Mcp,
        NativeFamily::CellBudget,
    ]
    .into_iter()
    .filter(|family| {
        gate.admit(CallKind::Native {
            family: *family,
            name: "native",
        })
        .is_ok()
    })
    .collect();
    (requests, natives)
}

/// The kernel's reports, which every gate admits.
const KERNEL_REPORTS: [&str; 17] = [
    "bash.completed",
    "bash.consumed",
    "bash.quiet",
    "call.refused",
    "cell.completed",
    "cell.consumed",
    "command_cache.fact",
    "edit.fact",
    "edit_check.fact",
    "elevation.fact",
    "git_guard.fact",
    "image.attached",
    "mcp.called",
    "output.condensed",
    "rizin.used",
    "shell.fact",
    "tests.summary",
];

/// Each reach of a read-only worker is admitted exactly its set, whatever
/// its task's trust, and never both: a local worker the untrusted set (the
/// file reads under its directory, its own context and todo list, the end
/// of its turn, the kernel's reports, and of the natives the file readers);
/// a web worker the web reads and the kernel's reports, and no native.
/// Everything else is refused naming the worker.
#[test]
fn each_read_only_reach_is_admitted_only_its_pinned_set() {
    use pa_core::kernel::{CallKind, CallPolicy as _, NativeFamily};

    let dir = tempfile::tempdir().expect("temp dir");
    let local = super::TrustGate::read_only_worker(dir.path(), WorkerReach::Local);
    let web = super::TrustGate::read_only_worker(
        dir.path(),
        WorkerReach::Web {
            domains: Vec::new(),
        },
    );
    let untrusted = super::TrustGate::untrusted(dir.path());
    let with_reports = |others: &[&'static str]| {
        let mut set: Vec<&str> = KERNEL_REPORTS.iter().chain(others).copied().collect();
        set.sort_unstable();
        set
    };
    let fs_write = serde_json::json!({ "path": dir.path().join("x") });
    assert_eq!(
        (
            admitted_by(&local, dir.path()),
            admitted_by(&web, dir.path()),
            admitted_by(&untrusted, dir.path()),
            local
                .admit(CallKind::HostRequest {
                    kind: "fs.write",
                    payload: &fs_write,
                })
                .map_err(|refused| refused.to_string()),
        ),
        (
            (
                with_reports(&[
                    "context_edit.status",
                    "ctx.grep",
                    "ctx.info",
                    "ctx.page",
                    "ctx.tail",
                    "fs.find",
                    "fs.glob",
                    "fs.grep",
                    "fs.read",
                    "rlm.end_turn",
                    "todo.get",
                    "todo.set",
                    "todo.update",
                ]),
                vec![NativeFamily::FileRead],
            ),
            (
                with_reports(&["web.crawl", "web.read", "web.search",]),
                Vec::new(),
            ),
            admitted_by(&local, dir.path()),
            Err("refused for a read-only worker: fs.write".to_string()),
        )
    );
}

/// A web worker reads only `http` and `https` URLs, and with `domains`
/// only those hosts and their subdomains; a refusal names the worker.
#[test]
fn a_web_workers_reads_stay_on_its_domains() {
    use pa_core::kernel::{CallKind, CallPolicy as _};

    let dir = tempfile::tempdir().expect("temp dir");
    let web = super::TrustGate::read_only_worker(
        dir.path(),
        WorkerReach::Web {
            domains: vec!["example.org".to_string()],
        },
    );
    let read = |url: &str| {
        let payload = serde_json::json!({ "url": url });
        web.admit(CallKind::HostRequest {
            kind: "web.read",
            payload: &payload,
        })
        .map_err(|refused| refused.to_string())
    };
    let refused = Err("refused for a read-only worker: web.read".to_string());
    assert_eq!(
        [
            read("https://example.org/a"),
            read("http://Docs.Example.org:8080/b?c"),
            read("https://example.org.evil.test/"),
            read("https://user@evil.test/@example.org"),
            read("file:///etc/hosts"),
            read("/etc/hosts"),
        ],
        [
            Ok(()),
            Ok(()),
            refused.clone(),
            refused.clone(),
            refused.clone(),
            refused,
        ]
    );
}

/// A worktree worker is admitted the local set and the file writes under
/// its worktree, and `bash` only when its event was trusted; never the web.
/// A write outside it is refused naming the worktree worker.
#[test]
fn a_worktree_worker_is_admitted_only_its_pinned_set() {
    use pa_core::kernel::{CallKind, CallPolicy as _, NativeFamily};

    let dir = tempfile::tempdir().expect("temp dir");
    let worker =
        |shell| super::TrustGate::read_only_worker(dir.path(), WorkerReach::Worktree { shell });
    let (allowed, refused) = (
        worker(crate::session::WorktreeShell::Allowed),
        worker(crate::session::WorktreeShell::Refused),
    );
    let local = super::TrustGate::read_only_worker(dir.path(), WorkerReach::Local);
    let (mut writes, _) = admitted_by(&local, dir.path());
    writes.extend(["fs.edit", "fs.write"]);
    writes.sort_unstable();
    let outside = serde_json::json!({ "path": "/etc/hosts" });
    assert_eq!(
        (
            admitted_by(&allowed, dir.path()),
            admitted_by(&refused, dir.path()),
            allowed
                .admit(CallKind::HostRequest {
                    kind: "fs.write",
                    payload: &outside,
                })
                .map_err(|refused| refused.to_string()),
        ),
        (
            (
                writes.clone(),
                vec![
                    NativeFamily::Bash,
                    NativeFamily::FileRead,
                    NativeFamily::FileWrite
                ],
            ),
            (
                writes,
                vec![NativeFamily::FileRead, NativeFamily::FileWrite]
            ),
            Err("refused for a worktree worker: fs.write".to_string()),
        )
    );
}
