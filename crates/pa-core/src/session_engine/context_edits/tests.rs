use std::sync::Arc;

use pa_agent::agent::{Agent, AgentInitialState, AgentOptions};
use pa_agent::types::ToolResultMessage;
use serde_json::json;

use super::*;
use crate::kernel::shared::HostRequestPayload;
use crate::session::manager::SessionManager;
use crate::session_engine::turn_boundary::{ModelInfo, TurnBoundaryRuntime};

fn result(id: &str, text: &str) -> AgentMessage {
    AgentMessage::Standard(Message::ToolResult(ToolResultMessage {
        tool_call_id: id.to_string(),
        tool_name: pa_types::ai::KERNEL_TOOL_NAME.to_string(),
        content: vec![ToolResultContent::text(text)],
        details: None,
        is_error: false,
        timestamp: 0,
    }))
}

/// Each result's text blocks, in order.
fn texts(messages: &[AgentMessage]) -> Vec<Vec<String>> {
    messages
        .iter()
        .filter_map(|message| match message {
            AgentMessage::Standard(Message::ToolResult(result)) => Some(
                result
                    .content
                    .iter()
                    .filter_map(|block| match block {
                        ToolResultContent::Text(block) => Some(block.text.clone()),
                        ToolResultContent::Image(_) => None,
                    })
                    .collect(),
            ),
            AgentMessage::Standard(_) | AgentMessage::Custom(_) => None,
        })
        .collect()
}

fn conversation() -> Vec<AgentMessage> {
    vec![
        result("call-a", "ran the tests\n3 passed"),
        result("call-b", "\nlooked in the wrong crate\n…"),
        result("call-c", "the bug is in parse()"),
    ]
}

/// A session with `messages` and its transcript, bound as a running session's are.
fn bound(
    root: &std::path::Path,
    messages: Vec<AgentMessage>,
) -> (
    Arc<TurnBoundaryRequests>,
    Arc<tokio::sync::Mutex<SessionManager>>,
) {
    let requests = Arc::new(TurnBoundaryRequests::new());
    let session = Arc::new(tokio::sync::Mutex::new(SessionManager::in_memory(root)));
    requests.bind(TurnBoundaryRuntime {
        agent: Arc::new(Agent::new(AgentOptions {
            initial_state: AgentInitialState {
                system_prompt: Some("s".to_string()),
                model: None,
                thinking_level: None,
                tools: None,
                messages: Some(messages),
            },
            stream_fn: None,
            ..Default::default()
        })),
        session: Arc::clone(&session),
        context_window: None,
        model_info: ModelInfo {
            id: "faux-1".to_string(),
            provider: "faux".to_string(),
            input: Vec::new(),
        },
    });
    (requests, session)
}

async fn call(handlers: &HostRequestHandlers, request: &str, data: Value) -> anyhow::Result<Value> {
    let handler = handlers.get(request).expect("registered").clone();
    handler(HostRequestPayload { data }).await
}

async fn view(edits: &ContextEdits, messages: Vec<AgentMessage>) -> Vec<Vec<String>> {
    let identity: TransformContextFn =
        Arc::new(|messages, _signal| Box::pin(async move { Ok(messages) }));
    let viewed = edits.view(identity)(messages, pa_agent::abort::AbortSignal::never())
        .await
        .expect("view");
    texts(&viewed)
}

/// A drop replaces its result with a stub that carries the note, a note on a kept result follows
/// it, and every kept result ends with its handle; a restore brings the dropped result back. The
/// edits are saved in the transcript: a session reopened on it renders the same view.
#[tokio::test]
async fn edits_change_only_the_view_and_survive_reopening_the_transcript() {
    let root = tempfile::tempdir().unwrap();
    let (requests, session) = bound(root.path(), conversation());
    let edits = ContextEdits::load(None, []);
    let mut handlers = HostRequestHandlers::default();
    edits.register(&mut handlers, &requests, None);
    let (a, b, c) = (handle("call-a"), handle("call-b"), handle("call-c"));

    let dropped = call(
        &handlers,
        "context_edit.apply",
        json!({ "drop": [b.clone()], "note": "wrong crate" }),
    )
    .await
    .unwrap();
    call(
        &handlers,
        "context_edit.apply",
        json!({ "note": "parse() only for empty input", "at": "call-c" }),
    )
    .await
    .unwrap();
    let edited = view(&edits, conversation()).await;
    let reopened = ContextEdits::load(None, session.lock().await.get_branch(None));
    let reopened_view = view(&reopened, conversation()).await;
    call(
        &handlers,
        "context_edit.apply",
        json!({ "restore": [b.clone()] }),
    )
    .await
    .unwrap();
    let restored = view(&edits, conversation()).await;

    let expected = vec![
        vec!["ran the tests\n3 passed".to_string(), format!("[result {a}]")],
        vec![format!(
            "[dropped {b}: looked in the wrong crate; note: wrong crate] (context-edit #:restore (list \"{b}\")) brings it back"
        )],
        vec![
            "the bug is in parse()".to_string(),
            "[note] parse() only for empty input".to_string(),
            format!("[result {c}]"),
        ],
    ];
    assert_eq!(
        (dropped, &edited, &reopened_view, restored[1].clone()),
        (
            json!({
                "enabled": true,
                "dropped": [b.clone()],
                "notes": { b.clone(): "wrong crate" },
            }),
            &expected,
            &expected,
            vec![
                "\nlooked in the wrong crate\n…".to_string(),
                "[note] wrong crate".to_string(),
                format!("[result {b}]"),
            ],
        )
    );
}

/// With `contextEdits.enabled: false` an edit is refused and the view is left as it was, a
/// handle the context does not hold is refused, and a refused call saves nothing.
#[tokio::test]
async fn an_edit_is_refused_when_the_setting_is_off_or_the_handle_unknown() {
    let root = tempfile::tempdir().unwrap();
    let (requests, session) = bound(root.path(), conversation());
    let off = ContextEdits::load(
        Some(&ContextEditsSettings {
            enabled: Some(false),
        }),
        [],
    );
    let on = ContextEdits::load(None, []);
    let (mut off_handlers, mut on_handlers) = (
        HostRequestHandlers::default(),
        HostRequestHandlers::default(),
    );
    off.register(&mut off_handlers, &requests, None);
    on.register(&mut on_handlers, &requests, None);
    let refusals = [
        call(
            &off_handlers,
            "context_edit.apply",
            json!({ "drop": [handle("call-a")] }),
        )
        .await,
        call(
            &on_handlers,
            "context_edit.apply",
            json!({ "drop": ["ffffffff"] }),
        )
        .await,
    ]
    .map(|outcome| outcome.expect_err("refused").to_string());
    assert_eq!(
        (
            refusals,
            view(&off, conversation()).await,
            session.lock().await.get_branch(None).len(),
        ),
        (
            [
                "context-edit is off: the user set \"contextEdits\": {\"enabled\": false} in the settings"
                    .to_string(),
                "context-edit: no result in the context has the handle ffffffff".to_string(),
            ],
            texts(&conversation()),
            0,
        )
    );
}
