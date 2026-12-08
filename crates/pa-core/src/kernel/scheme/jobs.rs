//! The job verbs: one set of functions for every kind of background work a
//! cell holds a handle to.
//!
//! - `(job-status handle kind: tail:)`: where it stands, without
//!   waiting.
//! - `(job-wait handle [seconds] kind:)`: wait for it, for a bounded time;
//!   `(job-wait kind: "message" timeout-ms: sender: sender-role:)` waits
//!   for a family member's direct message instead.
//! - `(job-cancel handle kind: signal: grace-ms: delete: force:)`: stop
//!   it.
//! - `(job-list [target] kind: persistent: children: recent: limit:
//!   max-chars:)`: the jobs there are, or the family roster.
//!
//! A handle is a background cell's id or state, a `bash` job's id, result or
//! snapshot, a direct child's name, id, spawn handle or row (a list of them
//! for a joint wait), a rizin session's id or
//! hash, or a worktree's row (its name with `kind: "worktree"`). Each verb
//! routes to the operation its kind already had (`%cell`, the `bash-*`
//! natives, the `rlm.*` host requests, `%rz-call`,
//! `%worktree-call`, the `agent_observe.*` requests), which keep their own
//! cancellation, call-policy gate and reply shape; `jobs/api.scm` says how a
//! handle's kind is told.

use super::engine::KernelEngine;
use super::sources::{self, Source};
use anyhow::anyhow;

#[cfg(test)]
mod tests;

/// The verbs, loaded after every source whose operations they route to.
pub(super) const API: &Source = sources::named("jobs/api");

/// Define the job verbs in a session's `engine`, whose cell, bash and host
/// APIs are already loaded.
///
/// # Errors
///
/// The Scheme definitions failed to load.
pub(super) fn load(engine: &mut dyn KernelEngine) -> anyhow::Result<()> {
    engine
        .load(API.text)
        .map_err(|error| anyhow!("the Scheme job verbs failed to load: {error}"))
}
