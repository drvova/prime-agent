//! The `git_guard.fact` host request: each destructive git command the
//! kernel's `bash` guard stopped, or let run under `#:allow-destructive`
//! after saving a snapshot, so the session can count them (adoption
//! telemetry). Never the command, a path, a branch, or output. The kernel
//! sends it without awaiting the reply.

use std::sync::Arc;

use serde_json::{json, Value};

use crate::kernel::shared::{host_handler, HostRequestHandlers};

/// What the guard did with one destructive git command that would have lost
/// work.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum GitGuardOutcome {
    /// The `bash` call was refused: nothing of it ran.
    Refused,
    /// `#:allow-destructive #t`: a snapshot was saved and the command ran.
    Overridden,
}

impl GitGuardOutcome {
    pub(crate) fn wire(self) -> &'static str {
        match self {
            GitGuardOutcome::Refused => "refused",
            GitGuardOutcome::Overridden => "overridden",
        }
    }
}

/// Hears each reported command.
pub(crate) type GitGuardObserver = Arc<dyn Fn(GitGuardOutcome) + Send + Sync>;

/// Register `git_guard.fact` (a session without telemetry counts nothing).
pub(crate) fn register_git_guard_handler(
    handlers: &mut HostRequestHandlers,
    observer: Option<GitGuardObserver>,
) {
    handlers.register(
        "git_guard.fact",
        host_handler(move |payload| {
            let observer = observer.clone();
            Box::pin(async move {
                let outcome = [GitGuardOutcome::Refused, GitGuardOutcome::Overridden]
                    .into_iter()
                    .find(|outcome| {
                        payload.data.get("outcome").and_then(Value::as_str) == Some(outcome.wire())
                    })
                    .ok_or_else(|| anyhow::anyhow!("git_guard.fact: unknown outcome"))?;
                if let Some(observer) = observer {
                    observer(outcome);
                }
                Ok(json!({}))
            })
        }),
    );
}
