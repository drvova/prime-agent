//! The `logic` capability.

use super::super::{count, required, uuid, EventRule};

/// Kernel miniKanren (`mk-run`, `mk-run*`: relational search in a cell) adoption for one session
/// (v2), emitted at session end beside `agent session ended` (which sits near the backend's
/// 128-key cap) only when the session searched: runs started, and the answers the finished runs
/// returned. Counts only: never a goal, a term, or an answer.
pub(in crate::catalog) const AGENT_KERNEL_LOGIC: EventRule = EventRule {
    name: "agent kernel logic",
    since: 2,
    properties: &[
        ("session_id", required(uuid())),
        ("logic_run_count", required(count())),
        ("logic_answer_count", required(count())),
    ],
};
