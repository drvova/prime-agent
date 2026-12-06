//! A cell's scope over the background commands it starts.
//!
//! A command a cell starts that its call does not wait to its end (one
//! started with `background: #t`, or one whose wait handed it to the
//! background) belongs to that cell, unless it is `detach: #t` or a
//! persistent shell:
//!
//! - Stopping the cell (an aborted turn, `job-cancel` on the cell, the
//!   kernel's end) kills every command of its scope still running; their
//!   results are not announced (the cell was stopped, as a command its call
//!   waited for is).
//! - The session hears of the scope's commands once, when the last of them
//!   has ended after the cell: one `[jobs-done]` notice with a line per
//!   command in the order they started and each one's output tail, in place
//!   of a `[bash-done]` per command. A scope with one command left to
//!   announce gets that command's own `[bash-done]`. Reading every command
//!   of a sent `[jobs-done]` withdraws it (`bash.consumed` with `jobs`).
//!   A session whose `kernelMergedJobNotices` setting is `false`
//!   ([`crate::kernel::shared::JobNotices::PerJob`]) tells each of them on
//!   its own as it ends instead; the scope still stops them with the cell.
//!
//! A detached command and a persistent shell outlive their cell, and each
//! has its own `[bash-done]` as before.

use std::collections::HashMap;
use std::sync::Arc;

use serde_json::{json, Value};

use super::job::{lock, Job, Notice};
use super::Session;
use crate::tools::tool_definition::AbortSignal;

/// How many scopes are kept: one per cell that started a scoped command,
/// the oldest dropped first (the kernel keeps only its last ended jobs).
const SCOPES_KEPT: usize = 64;

/// The scopes of the cells that started scoped commands, by cell number.
#[derive(Default)]
pub(super) struct Scopes {
    by_cell: HashMap<u64, Scope>,
}

/// One cell's scoped commands.
#[derive(Default)]
struct Scope {
    /// In the order they started.
    jobs: Vec<Arc<Job>>,
    /// Its notice was sent or given up on: the commands it named, if it was
    /// a `[jobs-done]` the host took.
    settled: Option<Vec<Arc<Job>>>,
}

/// What a scoped command's end owes the session.
pub(super) enum Settled {
    /// Not this command's to tell: it is not the scope's last, or nothing
    /// is due.
    Nothing,
    /// These commands' ends, in their start order: one gets its own
    /// `[bash-done]`, two or more a `[jobs-done]`.
    Announce(Vec<Arc<Job>>),
}

/// Put `job`, started by the running cell (`stop` is its signal), in that
/// cell's scope; stopping the cell kills it.
pub(super) fn join(session: &Arc<Session>, job: &Arc<Job>, stop: AbortSignal) {
    {
        let mut scopes = lock(&session.scopes);
        if !scopes.by_cell.contains_key(&job.cell) && scopes.by_cell.len() >= SCOPES_KEPT {
            if let Some(oldest) = scopes.by_cell.keys().min().copied() {
                scopes.by_cell.remove(&oldest);
            }
        }
        scopes
            .by_cell
            .entry(job.cell)
            .or_default()
            .jobs
            .push(Arc::clone(job));
    }
    let (session, job) = (Arc::clone(session), Arc::clone(job));
    session.runtime.clone().spawn(async move {
        tokio::select! {
            () = stop.cancelled() => {}
            () = job.until(|job| lock(&job.state).reaped) => return,
        }
        // The cell was stopped: its commands go with it, unannounced.
        let running = {
            let mut state = lock(&job.state);
            state.notice = Notice::Waived;
            state.finished.is_none()
        };
        if running {
            job.kill(&session.runtime, super::Signal::Term, super::TERM_GRACE);
        }
    });
}

/// Whether `job` belongs to a scope.
pub(super) fn scoped(session: &Session, job: &Job) -> bool {
    lock(&session.scopes)
        .by_cell
        .get(&job.cell)
        .is_some_and(|scope| {
            scope
                .jobs
                .iter()
                .any(|member| std::ptr::eq(member.as_ref(), job))
        })
}

/// `job`, of a scope, has ended and been reaped after its cell: the scope's
/// notice is this call's to send once every command of the scope has, and
/// none was sent yet.
pub(super) fn settle(session: &Session, job: &Job) -> Settled {
    let mut scopes = lock(&session.scopes);
    let Some(scope) = scopes.by_cell.get_mut(&job.cell) else {
        return Settled::Nothing;
    };
    let all_ended = scope.jobs.iter().all(|member| {
        let state = lock(&member.state);
        state.finished.is_some() && state.reaped
    });
    if !all_ended || scope.settled.is_some() {
        return Settled::Nothing;
    }
    let due: Vec<Arc<Job>> = scope
        .jobs
        .iter()
        .filter(|member| lock(&member.state).notice == Notice::Due)
        .cloned()
        .collect();
    scope.settled = Some(Vec::new());
    if due.is_empty() {
        Settled::Nothing
    } else {
        Settled::Announce(due)
    }
}

/// The host took the `[jobs-done]` notice for `jobs`: each is marked sent
/// unless it was read meanwhile. Returns the withdrawal to send when every
/// one of them was.
pub(super) fn sent(session: &Session, jobs: &[Arc<Job>]) -> Option<Value> {
    let mut all_read = true;
    for job in jobs {
        let mut state = lock(&job.state);
        if state.notice == Notice::Waived {
            continue;
        }
        state.notice = Notice::Sent;
        all_read = false;
    }
    if let Some(first) = jobs.first() {
        if let Some(scope) = lock(&session.scopes).by_cell.get_mut(&first.cell) {
            scope.settled = Some(jobs.to_vec());
        }
    }
    all_read.then(|| withdrawal(jobs))
}

/// Which notice a command's read withdraws.
pub(super) enum Read {
    /// Its own `[bash-done]`.
    Own,
    /// The `[jobs-done]` that named it: the withdrawal once every command
    /// it named was read, `None` before.
    Named(Option<Value>),
}

/// A command whose result a cell read, after its notice was sent.
pub(super) fn read(session: &Session, job: &Job) -> Read {
    let scopes = lock(&session.scopes);
    let named = scopes
        .by_cell
        .get(&job.cell)
        .and_then(|scope| scope.settled.as_ref())
        .filter(|named| {
            named.len() >= 2
                && named
                    .iter()
                    .any(|member| std::ptr::eq(member.as_ref(), job))
        });
    match named {
        None => Read::Own,
        Some(named) => Read::Named(
            named
                .iter()
                .all(|member| lock(&member.state).notice == Notice::Waived)
                .then(|| withdrawal(named)),
        ),
    }
}

/// The `bash.consumed` payload that withdraws the `[jobs-done]` notice
/// naming `jobs`.
fn withdrawal(jobs: &[Arc<Job>]) -> Value {
    json!({
        "jobs": jobs
            .iter()
            .map(|job| json!({ "pid": job.pid, "command": super::capped(&job.command) }))
            .collect::<Vec<_>>(),
    })
}
