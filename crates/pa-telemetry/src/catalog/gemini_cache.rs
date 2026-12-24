//! Gemini explicit context caching's adoption event.

use super::{count, required, uuid, EventRule};

/// Gemini explicit context caching (`cachedContents`) for one session's process (v2), emitted at
/// session close beside `agent session ended` when a Gemini request made, used or fell back from
/// an explicit cache entry: entries created, requests sent naming an entry, and requests that went
/// out uncached because a create failed or the API refused the entry they named. Counts only:
/// never a cache name, model, prompt or tool.
pub(super) const AGENT_GEMINI_CACHE: EventRule = EventRule {
    name: "agent gemini cache",
    since: 2,
    properties: &[
        ("session_id", required(uuid())),
        ("gemini_cache_created_count", required(count())),
        ("gemini_cache_hit_count", required(count())),
        ("gemini_cache_fallback_count", required(count())),
    ],
};
