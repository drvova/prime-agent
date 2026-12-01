//! The `refine` capability's automatic side: the reviews auto-refine starts on its own.

use super::super::{count, required, uuid, EventRule};

/// Auto-refine adoption for one session (v2), emitted at session end beside `agent session ended`
/// only when the session started a review: reviews a compaction armed, reviews a turn interval
/// armed, and how many of those ran under `autoRefine.everyTurn` (a reflection per turn). Counts
/// only: never a prompt, a transcript, or a harness entry.
pub(in crate::catalog) const AGENT_AUTO_REFINE: EventRule = EventRule {
    name: "agent auto refine",
    since: 2,
    properties: &[
        ("session_id", required(uuid())),
        ("auto_refine_compact_review_count", required(count())),
        ("auto_refine_turn_review_count", required(count())),
        ("auto_refine_every_turn_review_count", required(count())),
    ],
};
