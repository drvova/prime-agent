//! The job verbs: one set of functions for every kind of background work a
//! cell holds a handle to.
//!
//! - `(job-status handle #:kind #:tail #:graph)`: where it stands, without
//!   waiting.
//! - `(job-wait handle [seconds] #:kind)`: wait for it, for a bounded time;
//!   `(job-wait #:kind "message" #:timeout-ms #:sender #:sender-role)` waits
//!   for a family member's direct message instead.
//! - `(job-cancel handle #:kind #:signal #:grace-ms #:delete #:force)`: stop
//!   it (a paused factory run is continued with `factory-run #:resume`).
//! - `(job-list [target] #:kind #:persistent #:children #:recent #:limit
//!   #:max-chars)`: the jobs there are, or the family roster.
//!
//! A handle is a background cell's id or state, a `bash` job's id, result or
//! snapshot, a direct child's name, id, spawn handle or row (a list of them
//! for a joint wait), a factory run's id or reply, a rizin session's id or
//! hash, or a worktree's row (its name with `#:kind "worktree"`). Each verb
//! routes to the operation its kind already had (`%cell`, the `bash-*`
//! natives, the `rlm.*` host requests, the factory's operations, `%rz-call`,
//! `%worktree-call`, the `agent_observe.*` requests), which keep their own
//! cancellation, call-policy gate and reply shape; `jobs/api.scm` says how a
//! handle's kind is told.
//!
//! The functions the verbs replaced stay callable for one release as
//! deprecated aliases (`jobs/deprecated.scm`, listed in
//! `deprecated/aliases.txt`): each prints its notice once per kernel through
//! `%deprecated` (`deprecated.rs`), and the reference documents none of them.

use super::engine::KernelEngine;
use anyhow::anyhow;

#[cfg(test)]
mod tests;

/// The verbs, loaded after every source whose operations they route to.
pub(super) const API: &str = include_str!("jobs/api.scm");

/// The deprecated aliases: the next release deletes this file.
pub(super) const DEPRECATED: &str = include_str!("jobs/deprecated.scm");

/// Define the job verbs and the deprecated aliases in a session's `engine`,
/// whose cell, bash, host and factory APIs are already loaded.
///
/// # Errors
///
/// The Scheme definitions failed to load.
pub(super) fn load(engine: &mut dyn KernelEngine) -> anyhow::Result<()> {
    for (name, source) in [("api", API), ("deprecated aliases", DEPRECATED)] {
        engine
            .load(source)
            .map_err(|error| anyhow!("the Scheme job verbs ({name}) failed to load: {error}"))?;
    }
    Ok(())
}
