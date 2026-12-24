use std::sync::Arc;

use pa_agent::agent::{Agent, AgentInitialState, AgentOptions};
use pa_agent::scripted::ScriptedProvider;
use pa_agent::types::{Message, UserContent};
use serde_json::{json, Value};

use super::*;
use crate::kernel::shared::HostRequestPayload;
use crate::session::manager::SessionManager;
use crate::session_engine::rlm_usage::SessionUsageStore;

fn test_model() -> pa_agent::types::Model {
    serde_json::from_value(json!({
        "id": "m", "name": "m", "api": "openai-completions", "provider": "test",
        "baseUrl": "http://localhost", "reasoning": false, "input": ["text", "image"],
        "cost": { "input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0 },
        "contextWindow": 100_000, "maxTokens": 8000
    }))
    .unwrap()
}

struct Fixture {
    provider: Arc<ScriptedProvider>,
    handlers: HostRequestHandlers,
    _agent: Arc<Agent>,
    _dir: tempfile::TempDir,
}

/// A session whose model answers from the scripted provider, its settings (none) and agent
/// directory in a fresh directory.
fn fixture() -> Fixture {
    let provider = Arc::new(ScriptedProvider::new(test_model()));
    let agent = Arc::new(Agent::new(AgentOptions {
        session_id: Some("session-1".to_string()),
        initial_state: AgentInitialState {
            system_prompt: Some("main system prompt".to_string()),
            model: Some(test_model()),
            thinking_level: None,
            tools: Some(Vec::new()),
            messages: Some(Vec::new()),
        },
        stream_fn: Some(provider.stream_fn()),
        ..Default::default()
    }));
    let dir = tempfile::TempDir::new().unwrap();
    let session = Arc::new(tokio::sync::Mutex::new(SessionManager::in_memory(
        dir.path(),
    )));
    let host = Arc::new(ImageAskHost::default());
    host.bind(ImageAsker::new(
        Arc::downgrade(&agent),
        provider.stream_fn(),
        Arc::new(SessionUsageStore(session)),
        dir.path().to_path_buf(),
        dir.path().to_path_buf(),
    ));
    let mut handlers = HostRequestHandlers::new();
    register_image_ask_handler(&mut handlers, &host);
    Fixture {
        provider,
        handlers,
        _agent: agent,
        _dir: dir,
    }
}

async fn ask(fixture: &Fixture, data: Value) -> Result<Value, String> {
    let handler = fixture.handlers.get(IMAGE_DESCRIBE_REQUEST_TYPE).unwrap();
    handler(HostRequestPayload { data })
        .await
        .map_err(|error| format!("{error:#}"))
}

/// A question about an image on a session whose model sees images is one standalone request to
/// that model: the image, then the question, under the image instruction and no conversation;
/// its text is the answer.
#[tokio::test]
async fn a_question_goes_to_the_session_model_with_the_image() {
    let fixture = fixture();
    fixture
        .provider
        .push_text_turn("  The dialog says: Disk full.\n");
    let reply = ask(
        &fixture,
        json!({
            "type": IMAGE_DESCRIBE_REQUEST_TYPE,
            "images": [{"mimeType": "image/png", "data": "aGk="}],
            "question": "What does the dialog say?",
            "viewer": "session",
        }),
    )
    .await;
    let calls: Vec<(Option<String>, Vec<Message>)> = fixture
        .provider
        .calls()
        .into_iter()
        .map(|call| (call.system_prompt, call.messages))
        .collect();
    let sent: Vec<(Option<String>, Option<UserContent>)> = calls
        .into_iter()
        .map(|(system, messages)| {
            let content = match messages.as_slice() {
                [Message::User(user)] => Some(user.content.clone()),
                _ => None,
            };
            (system, content)
        })
        .collect();
    assert_eq!(
        (reply, sent),
        (
            Ok(json!({"text": "The dialog says: Disk full.", "model": "test/m"})),
            vec![(
                Some(INSTRUCTION.to_string()),
                Some(UserContent::Parts(vec![
                    UserPart::Image(ImageContent {
                        data: "aGk=".to_string(),
                        mime_type: "image/png".to_string(),
                    }),
                    UserPart::Text(TextContent {
                        text: "What does the dialog say?".to_string(),
                        text_signature: None,
                    }),
                ])),
            )],
        )
    );
}

/// Without an `imageModel` setting, a request for it is refused with how to set one, and no
/// model is called.
#[tokio::test]
async fn without_an_image_model_the_description_is_refused_with_how_to_set_one() {
    let fixture = fixture();
    let reply = ask(
        &fixture,
        json!({
            "type": IMAGE_DESCRIBE_REQUEST_TYPE,
            "images": [{"mimeType": "image/png", "data": "aGk="}],
            "question": null,
            "viewer": "imageModel",
        }),
    )
    .await;
    assert_eq!(
        (
            reply.is_err_and(|error| error.contains(
                "no imageModel is set to look at them. Set \"imageModel\" in settings.json"
            )),
            fixture.provider.calls().len(),
        ),
        (true, 0)
    );
}
