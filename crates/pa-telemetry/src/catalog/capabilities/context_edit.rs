//! The `context_edit` capability.

use super::super::{count, required, uuid, EventRule};

/// Kernel `context-edit` adoption for one session (v2), emitted at session end beside `agent
/// session ended` only when the session edited its context: results dropped from and restored to
/// the model's request view, notes set or cleared, and refused calls. Counts only: never a
/// handle, a note, or a result.
pub(in crate::catalog) const AGENT_CONTEXT_EDITS: EventRule = EventRule {
    name: "agent context edits",
    since: 2,
    properties: &[
        ("session_id", required(uuid())),
        ("context_edit_drop_count", required(count())),
        ("context_edit_restore_count", required(count())),
        ("context_edit_note_count", required(count())),
        ("context_edit_refused_count", required(count())),
    ],
};
