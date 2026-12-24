//! The `decision` capability: `rlm-decide` and `rlm-query`.

use super::super::{count, required, uuid, EventRule};

/// Kernel `rlm.decide(...)` adoption for one session (v2), emitted at session end beside `agent
/// session ended` only when the session asked for a decision: decisions made, decisions refused
/// at the per-cell bound, and failed decision calls. Counts only: never a question, an option,
/// or a choice.
pub(in crate::catalog) const AGENT_REPL_DECIDE: EventRule = EventRule {
    name: "agent repl decide",
    since: 2,
    properties: &[
        ("session_id", required(uuid())),
        ("decide_count", required(count())),
        ("decide_limited_count", required(count())),
        ("decide_failed_count", required(count())),
    ],
};

/// Kernel `rlm.query(...)` adoption for one session (v2), emitted at session end beside `agent
/// session ended` only when the session asked a query: queries answered and queries that failed
/// (a spending cap's refusal, a provider error, a timeout). Counts only: never a prompt, a
/// context, or an answer.
pub(in crate::catalog) const AGENT_REPL_QUERY: EventRule = EventRule {
    name: "agent repl query",
    since: 2,
    properties: &[
        ("session_id", required(uuid())),
        ("query_count", required(count())),
        ("query_failed_count", required(count())),
        ("query_model_count", required(count())),
    ],
};
