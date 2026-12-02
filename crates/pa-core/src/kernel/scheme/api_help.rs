//! `(api-help [topic])`: the kernel API reference, read from inside a cell.
//!
//! The system prompt carries each function's call form; its full entry
//! (result shape, options, defaults) is printed here on demand, from the doc
//! files the prompt is spliced from ([`crate::prompts::layers::API_DOCS`]).
//! Without an argument it prints the topics; with a topic's name that topic;
//! with a function's name that function's entry.
//!
//! `(api-help #:search query #:limit)`: the passages of the same reference that best match the
//! words of `query`, ranked with BM25 ([`crate::prompts::layers::api_search`]), so a cell finds a function
//! or a detail without knowing its name or topic.

use std::sync::Arc;

use anyhow::anyhow;

use super::engine::{Arity, KernelEngine, Reply};

use crate::kernel::shared::{ReferenceLookupFact, ReferenceLookupObserver};

/// The Scheme side, loaded once `%api-help-text` and `%api-search-text`
/// are defined.
pub(super) const SCHEME: &str = r##"
(define (api-help [topic #f] #:search [query #f] #:limit [limit 5])
  (cond
    [(and topic query) (error "api-help: pass a topic or #:search, not both")]
    [query
     (unless (string? query)
       (error "api-help: #:search must be a string"))
     (let ([limit (%integer "api-help" "#:limit" limit)])
       (unless (> limit 0)
         (error "api-help: #:limit must be at least 1"))
       (display (%api-search-text query limit)))]
    [else
     (display (%api-help-text (or topic "")))]))
"##;

/// Define `(api-help [topic] #:search #:limit)` in a session's `engine`;
/// `observer` hears each call.
///
/// # Errors
///
/// The Scheme definition failed to load.
pub(super) fn register(
    engine: &mut dyn KernelEngine,
    observer: Option<ReferenceLookupObserver>,
) -> anyhow::Result<()> {
    let heard = observer.clone();
    engine.define_primitive(
        "%api-help-text",
        Arity::Exactly(1),
        Arc::new(move |arguments| {
            if let Some(observer) = &heard {
                observer(ReferenceLookupFact::Help);
            }
            Ok(Reply::Text(crate::prompts::layers::api_help(
                arguments.text(0)?,
            )))
        }),
    );
    engine.define_primitive(
        "%api-search-text",
        Arity::Exactly(2),
        Arc::new(move |arguments| {
            let query = arguments.text(0)?;
            let limit = arguments
                .data(1)?
                .as_u64()
                .and_then(|limit| usize::try_from(limit).ok())
                .ok_or_else(|| "%api-search-text: the limit is not a count".to_string())?;
            let found = crate::prompts::layers::api_search(query, limit);
            if let Some(observer) = &observer {
                observer(if found.is_some() {
                    ReferenceLookupFact::SearchFound
                } else {
                    ReferenceLookupFact::SearchMissed
                });
            }
            Ok(Reply::Text(found.unwrap_or_else(|| {
                format!(
                    "api-help: nothing in the reference matches {query:?}.\n{}",
                    crate::prompts::layers::api_help("")
                )
            })))
        }),
    );
    engine
        .load(SCHEME)
        .map_err(|error| anyhow!("the Scheme API reference functions failed to load: {error}"))?;
    Ok(())
}
