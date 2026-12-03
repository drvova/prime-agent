//! The agents view's lane into a session's kernel, as both daemons answer it: the kernel's own
//! shell commands (`list_kernel_bash`, `tail_kernel_bash`, `kill_kernel_bash`, over
//! [`SessionEngine::bash_activity`]). The argument checks and their refusal texts and the reply
//! shapes live here, moved from the old worker's arms (pa-daemon `user_bash.rs`); the old worker
//! and the runtime daemon (`pa-runtime` `daemon/handlers/kernel_activity.rs`) call them.
//!
//! [`SessionEngine::bash_activity`]: super::engine::SessionEngine::bash_activity

use serde_json::{json, Value};

/// How many lines a `tail_kernel_bash` without `lines` reads.
const DEFAULT_TAIL_LINES: usize = 50;

/// What one kernel shell activity command asks the kernel.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KernelBashAction {
    /// `list_kernel_bash`: `{activities}`.
    List,
    /// `tail_kernel_bash`: `{id, tail}`.
    Tail,
    /// `kill_kernel_bash`: `{id, killed}`.
    Kill,
}

impl KernelBashAction {
    /// The kernel's name for the action ([`SessionEngine::bash_activity`]'s `action`).
    ///
    /// [`SessionEngine::bash_activity`]: super::engine::SessionEngine::bash_activity
    #[must_use]
    pub fn kernel_action(self) -> &'static str {
        match self {
            KernelBashAction::List => "list",
            KernelBashAction::Tail => "tail",
            KernelBashAction::Kill => "kill",
        }
    }
}

/// One kernel shell activity command, checked as the old worker checked it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KernelBashRequest {
    pub action: KernelBashAction,
    /// The command a `tail` or `kill` names (`activityId`).
    pub activity_id: Option<String>,
    /// How many lines a `tail` reads (1 to 200; 50 when the command names none).
    pub lines: usize,
}

impl KernelBashRequest {
    /// The command's `action` with its payload's `activityId` and `lines`.
    ///
    /// # Errors
    ///
    /// The old refusal text: a `tail` or `kill` without an `activityId`, or a `tail` whose
    /// `lines` is not a count from 1 to 200.
    pub fn parse(action: KernelBashAction, payload: &Value) -> Result<Self, &'static str> {
        let activity_id = payload.get("activityId").and_then(Value::as_str);
        if action != KernelBashAction::List && activity_id.is_none_or(str::is_empty) {
            return Err("activityId is required");
        }
        let lines = match (action, payload.get("lines")) {
            (KernelBashAction::Tail, Some(value)) => value
                .as_u64()
                .filter(|lines| (1..=200).contains(lines))
                .and_then(|lines| usize::try_from(lines).ok())
                .ok_or("lines must be between 1 and 200")?,
            (KernelBashAction::List | KernelBashAction::Tail | KernelBashAction::Kill, _) => {
                DEFAULT_TAIL_LINES
            }
        };
        Ok(KernelBashRequest {
            action,
            activity_id: activity_id.map(str::to_string),
            lines,
        })
    }

    /// The command's reply from the kernel's `fields`: without the kernel frame's own `event`,
    /// `status`, `reason` and request `id`, and with the command's `activityId` as `id`.
    #[must_use]
    pub fn reply(&self, mut fields: Value) -> Value {
        if let Some(object) = fields.as_object_mut() {
            for key in ["event", "status", "reason", "id", "activityId"] {
                object.remove(key);
            }
            if let Some(activity_id) = &self.activity_id {
                object.insert("id".to_string(), json!(activity_id));
            }
        }
        fields
    }
}

#[cfg(test)]
mod tests;
