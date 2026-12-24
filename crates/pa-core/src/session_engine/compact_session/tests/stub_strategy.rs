//! Compact-session tests, the stub strategy: a compaction under
//! `compaction.strategy: "stub"` makes no model request and stores the stub
//! built from the removed rows.
use super::*;

fn assistant(
    content: Vec<pa_types::ai::AssistantContentBlock>,
    stop: pa_types::ai::StopReason,
) -> AgentMessage {
    AgentMessage::Assistant(AssistantMessage {
        content,
        api: "openai-completions".to_string(),
        provider: "test".to_string(),
        model: "m".to_string(),
        response_model: None,
        response_id: None,
        diagnostics: None,
        usage: pa_types::ai::Usage {
            input: 100,
            output: 20,
            total_tokens: 120,
            ..Default::default()
        },
        stop_reason: stop,
        stop_reason_raw: None,
        error_message: None,
        timestamp: 0,
        rest: serde_json::Map::default(),
    })
}

fn text(text: &str) -> pa_types::ai::AssistantContentBlock {
    pa_types::ai::AssistantContentBlock::Text(pa_types::ai::TextContent {
        text: text.to_string(),
        text_signature: None,
        rest: serde_json::Map::default(),
    })
}

/// A session whose first turn runs one cell and answers, then `later` text-only turns.
fn session_with_a_cell(cwd: &std::path::Path, later: usize) -> SessionManager {
    let mut session = SessionManager::in_memory(cwd);
    session
        .append_message(AgentMessage::User(pa_types::ai::UserMessage {
            content: UserContent::Text("Find the failing test\nand fix it".to_string()),
            timestamp: 0,
            rest: serde_json::Map::default(),
        }))
        .unwrap();
    let mut arguments = serde_json::Map::default();
    arguments.insert(
        "code".to_string(),
        serde_json::json!(";; run the suite to see what fails\n(bash \"make test\")"),
    );
    session
        .append_message(assistant(
            vec![pa_types::ai::AssistantContentBlock::ToolCall(
                pa_types::ai::ToolCall {
                    id: "call-1".to_string(),
                    name: "eval".to_string(),
                    arguments,
                    thought_signature: None,
                    rest: serde_json::Map::default(),
                },
            )],
            pa_types::ai::StopReason::ToolUse,
        ))
        .unwrap();
    session
        .append_message(AgentMessage::ToolResult(pa_types::ai::ToolResultMessage {
            tool_call_id: "call-1".to_string(),
            tool_name: "eval".to_string(),
            content: vec![pa_types::ai::UserContentBlock::Text(
                pa_types::ai::TextContent {
                    text: "1 failed".to_string(),
                    text_signature: None,
                    rest: serde_json::Map::default(),
                },
            )],
            details: None,
            is_error: false,
            timestamp: 0,
            rest: serde_json::Map::default(),
        }))
        .unwrap();
    session
        .append_message(assistant(
            vec![text("Fixed the off-by-one in parse.")],
            pa_types::ai::StopReason::Stop,
        ))
        .unwrap();
    for i in 0..later {
        session
            .append_message(AgentMessage::User(pa_types::ai::UserMessage {
                content: UserContent::Text(format!("turn {i} message with some words")),
                timestamp: 0,
                rest: serde_json::Map::default(),
            }))
            .unwrap();
        session
            .append_message(assistant(
                vec![text(&format!("reply {i}"))],
                pa_types::ai::StopReason::Stop,
            ))
            .unwrap();
    }
    session
}

fn options(model: pa_types::ai::Model, custom_instructions: Option<&str>) -> CompactOptions<'_> {
    CompactOptions {
        model,
        api_key: None,
        custom_instructions,
        settings: super::super::compaction::CompactionSettings {
            keep_recent_tokens: 20,
            strategy: super::super::compaction::CompactionStrategy::Stub,
            ..Default::default()
        },
        abort: None,
        harness_digest: None,
        auxiliary: None,
        semantic_edges: None,
        native: None,
        summary_delta: None,
    }
}

/// The stub strategy stores the removed rows' stub with no request; a `/compact` that names
/// instructions still summarizes.
#[tokio::test]
async fn a_stub_compaction_makes_no_request_and_stores_the_removed_rows() {
    let registration = faux_registration();
    let model = registration.get_model();
    let tmp = tempfile::tempdir().unwrap();

    let mut session = session_with_a_cell(tmp.path(), 1);
    let CompactOutcome::Ran(stub) = execute_compaction(&mut session, options(model.clone(), None))
        .await
        .unwrap()
    else {
        panic!("expected the stub compaction to run");
    };
    let mut summarized = session_with_a_cell(tmp.path(), 1);
    let CompactOutcome::Ran(instructed) =
        execute_compaction(&mut summarized, options(model, Some("focus on the fix")))
            .await
            .unwrap()
    else {
        panic!("expected the instructed compaction to run");
    };

    assert_eq!(
        (
            stub.entry.summary.as_str(),
            stub.entry.usage,
            stub.strategy,
            instructed.strategy,
            registration.call_count(),
        ),
        (
            "[compacted without a summary: 1 user prompt, 1 tool call and 0 replies were removed from the context. Their full rows stay in this session's transcript: read them with `(history-read start: 0 limit: 20)` (oldest first), or one call's code and result with `(history-read tool-call: id)` using an id below.]\n\n## Removed turns\n\n- user: Find the failing test\n  - eval call-1: run the suite to see what fails\n\n<user-messages>\nThe user's own messages from the compacted conversation, verbatim, newest first: [1] is the newest. Each still applies unless the user withdrew it later; where two disagree, the newer one (the lower number) wins.\n\n[1]\nFind the failing test\nand fix it\n</user-messages>",
            None,
            super::super::compaction::CompactionStrategy::Stub,
            super::super::compaction::CompactionStrategy::Summary,
            1,
        )
    );
    registration.unregister();
}
