//! The kernel miniKanren's adoption counts (`kernel::scheme::logic`). Each `mk-run` or `mk-run*`
//! sends one `logic.used` host request as it starts (`{"fact": "run", "count": 1}`) and one as it
//! returns (`{"fact": "answer", "count": <answers>}`), which this handler folds into the session's
//! `agent kernel logic` counters. Never a goal, a term, or an answer.

use std::sync::Arc;

use serde_json::{json, Value};

use crate::kernel::shared::{host_handler, HostRequestHandlers};

/// Observes each counted fact, by its property name and count (adoption telemetry).
pub(crate) type LogicObserver = Arc<dyn Fn(&'static str, u64) + Send + Sync>;

/// Register `logic.used`. Without telemetry the observer is `None` and the request only answers.
pub(crate) fn register_logic_usage(
    handlers: &mut HostRequestHandlers,
    observer: Option<LogicObserver>,
) {
    handlers.register(
        "logic.used",
        host_handler(move |payload| {
            let observer = observer.clone();
            async move {
                let property = match payload.data.get("fact").and_then(Value::as_str) {
                    Some("run") => "logic_run_count",
                    Some("answer") => "logic_answer_count",
                    Some(other) => anyhow::bail!("unknown logic.used fact {other:?}"),
                    None => anyhow::bail!("logic.used needs a string fact"),
                };
                let count = payload
                    .data
                    .get("count")
                    .and_then(Value::as_u64)
                    .ok_or_else(|| anyhow::anyhow!("logic.used needs a whole count"))?;
                if let Some(observer) = &observer {
                    observer(property, count);
                }
                Ok(json!({}))
            }
        }),
    );
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use super::*;
    use crate::kernel::shared::HostRequestPayload;

    /// Each fact counts under its property by its count; an unknown fact or a missing count is
    /// refused and counts nothing.
    #[tokio::test]
    async fn each_fact_counts_under_its_property_and_unknown_facts_are_refused() {
        let seen = Arc::new(Mutex::new(Vec::new()));
        let mut handlers = HostRequestHandlers::new();
        let sink = Arc::clone(&seen);
        register_logic_usage(
            &mut handlers,
            Some(Arc::new(move |property, count| {
                sink.lock().unwrap().push((property, count));
            })),
        );
        let handler = handlers.get("logic.used").expect("registered");
        let mut replies = Vec::new();
        for data in [
            json!({"fact": "run", "count": 1}),
            json!({"fact": "answer", "count": 4}),
            json!({"fact": "goal", "count": 1}),
            json!({"fact": "run"}),
        ] {
            replies.push(
                handler(HostRequestPayload { data })
                    .await
                    .map_err(|error| error.to_string()),
            );
        }
        assert_eq!(
            (replies, seen.lock().unwrap().clone()),
            (
                vec![
                    Ok(json!({})),
                    Ok(json!({})),
                    Err("unknown logic.used fact \"goal\"".to_string()),
                    Err("logic.used needs a whole count".to_string()),
                ],
                vec![("logic_run_count", 1), ("logic_answer_count", 4)],
            )
        );
    }
}
