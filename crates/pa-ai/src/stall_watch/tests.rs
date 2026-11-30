use super::*;
use crate::event_stream::{initial_assistant_message, AssistantMessageEventStream};
use serde_json::Value;

fn model() -> Model {
    serde_json::from_value(serde_json::json!({
        "id": "m", "name": "m", "api": "openai-completions", "provider": "test",
        "baseUrl": "http://localhost", "reasoning": false, "input": ["text"],
        "cost": { "input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0 },
        "contextWindow": 100_000, "maxTokens": 8000
    }))
    .expect("model")
}

/// The `provider_stream_failure` diagnostic's `details.kind` of a terminal error message.
fn failure_kind(event: &AssistantMessageEvent) -> Option<String> {
    let AssistantMessageEvent::Error { error, .. } = event else {
        return None;
    };
    error
        .diagnostics
        .as_ref()?
        .iter()
        .find(|diagnostic| diagnostic.type_ == "provider_stream_failure")
        .and_then(|diagnostic| diagnostic.details.as_ref())
        .and_then(|details| details.get("kind"))
        .and_then(Value::as_str)
        .map(str::to_string)
}

/// A stream that keeps emitting is never cut, however long it runs; one that goes silent is cut
/// the timeout after its last event, as a `stream_drop` failure with its request cancelled.
#[tokio::test(start_paused = true)]
async fn a_stream_silent_for_the_timeout_is_cut_as_a_stream_drop() {
    let model = model();
    let (writer, mut reader) = AssistantMessageEventStream::new();
    let cancel = CancellationToken::new();
    reader.arm_stall_watch(
        StallWatch::new(STALL_TIMEOUT, cancel.clone(), &model),
        initial_assistant_message(&model.api, &model.provider, &model.id),
    );
    let partial = initial_assistant_message(&model.api, &model.provider, &model.id);
    writer.push(AssistantMessageEvent::Start {
        partial: partial.clone(),
    });
    // Ten minutes of deltas, each well inside the timeout.
    for _ in 0..4 {
        tokio::time::sleep(Duration::from_secs(150)).await;
        writer.push(AssistantMessageEvent::TextDelta {
            content_index: 0,
            delta: "more".to_string(),
            partial: partial.clone(),
        });
    }
    tokio::time::sleep(STALL_TIMEOUT.saturating_sub(Duration::from_secs(1))).await;
    let alive = (writer.is_done(), cancel.is_cancelled());
    tokio::time::sleep(Duration::from_secs(2)).await;

    // Drained only once the stream ended: an uncut stream would never end.
    let mut events = Vec::new();
    while writer.is_done() {
        let Some(event) = reader.next_event().await else {
            break;
        };
        events.push(event);
    }
    assert_eq!(
        (
            alive,
            writer.is_done(),
            cancel.is_cancelled(),
            events.len(),
            events.last().and_then(failure_kind),
        ),
        (
            (false, false),
            true,
            true,
            6,
            Some("stream_drop".to_string())
        )
    );
}
