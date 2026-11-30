use std::sync::Mutex;

use pa_agent::agent::{AgentInitialState, AgentOptions};
use pa_agent::scripted::ScriptedProvider;
use pa_agent::types::{AssistantMessage, AssistantMessageDiagnostic, Usage};

use super::*;

fn model(context_window: u64) -> Model {
    serde_json::from_value(serde_json::json!({
        "id": "m", "name": "m", "api": "openai-completions", "provider": "p",
        "baseUrl": "http://localhost", "reasoning": false, "input": ["text"],
        "cost": { "input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0 },
        "contextWindow": context_window, "maxTokens": 8000
    }))
    .unwrap()
}

fn overflow() -> AssistantMessage {
    AssistantMessage {
        content: Vec::new(),
        api: "openai-completions".to_string(),
        provider: "p".to_string(),
        model: "m".to_string(),
        response_model: None,
        response_id: None,
        diagnostics: Some(vec![AssistantMessageDiagnostic {
            kind: "provider_stream_failure".to_string(),
            timestamp: 0,
            error: None,
            details: Some(serde_json::json!({ "kind": "context_overflow" })),
        }]),
        usage: Usage::zero(),
        stop_reason: StopReason::Error,
        stop_reason_raw: None,
        error_message: Some("prompt is too long: the request exceeds the context window".into()),
        timestamp: 0,
    }
}

/// A request the provider rejects as too long lowers an unknown window to the request's
/// estimated size; the next session on the same model starts at that window from its first
/// request, while one on a model that states a smaller window keeps it.
#[tokio::test]
async fn a_rejection_teaches_the_window_and_the_next_session_starts_at_it() {
    let agent_dir = tempfile::tempdir().unwrap();
    let provider = Arc::new(ScriptedProvider::new(model(0)));
    let replies = Arc::new(Mutex::new(vec![overflow()]));
    let scripted: StreamFn = {
        let replies = Arc::clone(&replies);
        let fallback = provider.stream_fn();
        Arc::new(move |model, context, options| {
            let next = replies.lock().unwrap().pop();
            match next {
                Some(reply) => {
                    let (handle, stream) = pa_agent::stream::event_stream();
                    handle.push(AssistantMessageEvent::Error {
                        reason: StopReason::Error,
                        error: reply.clone(),
                    });
                    handle.end(Some(reply));
                    Box::pin(async move { Ok(Box::new(stream) as Box<dyn ModelStream>) })
                }
                None => fallback(model, context, options),
            }
        })
    };
    let session = |stated: u64| {
        let slot: Arc<OnceLock<Weak<Agent>>> = Arc::default();
        let agent = Arc::new(Agent::new(AgentOptions {
            initial_state: AgentInitialState {
                model: Some(model(stated)),
                tools: Some(Vec::new()),
                messages: Some(Vec::new()),
                ..Default::default()
            },
            stream_fn: Some(learn_windows(
                Arc::clone(&scripted),
                LearnedWindows::for_agent_dir(agent_dir.path()),
                Arc::clone(&slot),
            )),
            ..Default::default()
        }));
        let _ = slot.set(Arc::downgrade(&agent));
        agent
    };

    let first = session(0);
    let _ = first.prompt("a long request").await;
    let learned = first.state().await.model.context_window;
    provider.push_text_turn("ok");
    let second = session(0);
    let _ = second.prompt("next").await;
    provider.push_text_turn("ok");
    let smaller = session(5);
    let _ = smaller.prompt("next").await;

    assert_eq!(
        (
            learned > 0,
            second.state().await.model.context_window == learned,
            smaller.state().await.model.context_window,
        ),
        (true, true, 5)
    );
}
