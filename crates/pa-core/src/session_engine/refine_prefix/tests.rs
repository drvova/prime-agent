use std::sync::{Arc, Mutex};

use pa_agent::agent::{Agent, AgentInitialState, AgentOptions};
use pa_agent::scripted::ScriptedProvider;
use pa_agent::types::{AssistantMessage, StopReason, TextContent};

use super::*;
use crate::refinement::executor::{review_auto_refine, AutoRefineReviewContext};
use crate::refinement::planner::{
    AUTO_REFINE_REVIEW_MAX_OUTPUT_TOKENS, AUTO_REFINE_REVIEW_SYSTEM_PROMPT,
};
use crate::session_engine::tool_bridge::bridge_tool;
use crate::tools::tool_definition::{ToolDefinition, ToolExecutionResult};

fn model_json(id: &str, context_window: u64) -> serde_json::Value {
    serde_json::json!({
        "id": id, "name": id, "api": "openai-completions", "provider": "test",
        "baseUrl": "http://localhost", "reasoning": false, "input": ["text"],
        "cost": { "input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0 },
        "contextWindow": context_window, "maxTokens": 8000
    })
}

fn agent_model(id: &str, context_window: u64) -> pa_agent::types::Model {
    serde_json::from_value(model_json(id, context_window)).unwrap()
}

fn ai_model(id: &str, context_window: u64) -> pa_types::ai::Model {
    serde_json::from_value(model_json(id, context_window)).unwrap()
}

fn echo_tool() -> ToolDefinition {
    ToolDefinition {
        name: "eval".to_string(),
        label: "Eval".to_string(),
        description: "Runs a cell".to_string(),
        prompt_snippet: String::new(),
        parameters: serde_json::json!({ "type": "object", "properties": {}, "required": [] }),
        execution_mode: None,
        prepare_arguments: None,
        execute: Arc::new(|_id, _params, _signal, _on_update| {
            Box::pin(async { Ok(ToolExecutionResult::text("ran")) })
        }),
    }
}

/// The session's conversation: one ask and its answer.
fn conversation() -> Vec<AgentMessage> {
    vec![
        AgentMessage::user("remember that the tests run with make check"),
        AgentMessage::Standard(Message::Assistant(AssistantMessage {
            content: vec![AssistantContent::Text(TextContent {
                text: "Noted.".to_string(),
                text_signature: None,
            })],
            api: "openai-completions".to_string(),
            provider: "test".to_string(),
            model: "m".to_string(),
            response_model: None,
            response_id: None,
            diagnostics: None,
            usage: pa_agent::types::Usage::zero(),
            stop_reason: StopReason::Stop,
            stop_reason_raw: None,
            error_message: None,
            timestamp: 0,
        })),
    ]
}

fn session_agent(provider: &Arc<ScriptedProvider>, context_window: u64) -> Arc<Agent> {
    Arc::new(Agent::new(AgentOptions {
        session_id: Some("session-1".to_string()),
        initial_state: AgentInitialState {
            system_prompt: Some("main system prompt".to_string()),
            model: Some(agent_model("m", context_window)),
            thinking_level: None,
            tools: Some(vec![bridge_tool(echo_tool())]),
            messages: Some(conversation()),
        },
        stream_fn: Some(provider.stream_fn()),
        ..Default::default()
    }))
}

fn refiner(
    request: crate::session_engine::refine::AutoRefineRequest,
    agent: &Arc<Agent>,
    provider: &Arc<ScriptedProvider>,
    rounds: &Arc<Mutex<Vec<bool>>>,
) -> SharedPrefixRefiner {
    let convert: ConvertToLlmFn = Arc::new(|messages| {
        Box::pin(async move {
            Ok(crate::session_engine::messages::loop_convert_to_llm(
                messages,
            ))
        })
    });
    let rounds = Arc::clone(rounds);
    SharedPrefixRefiner::new(
        request,
        Arc::downgrade(agent),
        provider.stream_fn(),
        Arc::new(|messages, _signal| Box::pin(async move { Ok(messages) })),
        convert,
        Some(Arc::new(move |shared| rounds.lock().unwrap().push(shared))),
    )
}

/// On the shared prefix, the review goes out as the session's own request: its system prompt,
/// tools and conversation, then one message carrying the review's instructions, whose
/// `<conversation>` section points at the history instead of repeating it.
#[tokio::test]
async fn a_review_on_the_shared_prefix_is_the_sessions_request_plus_its_instructions() {
    let provider = Arc::new(ScriptedProvider::new(agent_model("m", 100_000)));
    provider.push_text_turn(r#"{"shouldRefine": false, "rationale": "nothing new"}"#);
    let agent = session_agent(&provider, 100_000);
    let rounds = Arc::new(Mutex::new(Vec::new()));
    let shared = refiner(
        crate::session_engine::refine::AutoRefineRequest::SharedPrefix,
        &agent,
        &provider,
        &rounds,
    );
    let model = ai_model("m", 100_000);
    let fork = shared
        .fork(&model, AUTO_REFINE_REVIEW_MAX_OUTPUT_TOKENS)
        .await
        .expect("the round forks the session's prefix");
    let review = review_auto_refine(
        &[],
        ConversationPlacement::History,
        &crate::refinement::empty_harness_state(),
        &[],
        &model,
        &AutoRefineReviewContext {
            reason: "turns".to_string(),
            turns_since_last_review: 25,
        },
        fork,
    )
    .await
    .unwrap();
    let calls = provider.calls();
    let request = &calls[0];
    let mut expected_messages =
        crate::session_engine::messages::loop_convert_to_llm(conversation());
    let instructions = match request.messages.last() {
        Some(Message::User(user)) => match &user.content {
            UserContent::Text(text) => text.clone(),
            UserContent::Parts(_) => String::new(),
        },
        _ => String::new(),
    };
    expected_messages.push(Message::User(pa_agent::types::UserMessage {
        content: UserContent::Text(instructions.clone()),
        timestamp: 0,
    }));
    let stamp = |messages: &[Message]| -> serde_json::Value {
        let mut value = serde_json::to_value(messages).unwrap();
        for message in value.as_array_mut().unwrap() {
            message["timestamp"] = serde_json::json!(0);
        }
        value
    };
    assert_eq!(
        (
            review.should_refine,
            calls.len(),
            request.system_prompt.clone(),
            request.tools.iter().map(|tool| tool.name.clone()).collect::<Vec<_>>(),
            stamp(&request.messages),
            instructions.starts_with(&format!(
                "<refiner_instructions>\n{AUTO_REFINE_REVIEW_SYSTEM_PROMPT}\n</refiner_instructions>\n\n<trigger>"
            )),
            instructions.contains(&format!(
                "<conversation>\n{}\n</conversation>",
                crate::refinement::executor::CONVERSATION_IN_HISTORY
            )),
            instructions.contains("make check"),
            rounds.lock().unwrap().clone(),
        ),
        (
            false,
            1,
            Some("main system prompt".to_string()),
            vec!["eval".to_string()],
            stamp(&expected_messages),
            true,
            true,
            false,
            vec![true],
        )
    );
}

/// A round falls back to its standalone request when the setting is off, the round runs on
/// another model than the session's, or the conversation would not leave room in the window;
/// each round counts by its path.
#[tokio::test]
async fn a_round_falls_back_to_its_own_request_when_the_prefix_cannot_serve_it() {
    let provider = Arc::new(ScriptedProvider::new(agent_model("m", 100_000)));
    let roomy = session_agent(&provider, 100_000);
    let cramped = session_agent(&provider, 20_000);
    let rounds = Arc::new(Mutex::new(Vec::new()));
    let output = AUTO_REFINE_REVIEW_MAX_OUTPUT_TOKENS;
    let forked = [
        refiner(
            crate::session_engine::refine::AutoRefineRequest::Standalone,
            &roomy,
            &provider,
            &rounds,
        )
        .fork(&ai_model("m", 100_000), output)
        .await
        .is_some(),
        refiner(
            crate::session_engine::refine::AutoRefineRequest::SharedPrefix,
            &roomy,
            &provider,
            &rounds,
        )
        .fork(&ai_model("other", 100_000), output)
        .await
        .is_some(),
        refiner(
            crate::session_engine::refine::AutoRefineRequest::SharedPrefix,
            &cramped,
            &provider,
            &rounds,
        )
        .fork(&ai_model("m", 20_000), 8_000)
        .await
        .is_some(),
        refiner(
            crate::session_engine::refine::AutoRefineRequest::SharedPrefix,
            &roomy,
            &provider,
            &rounds,
        )
        .fork(&ai_model("m", 100_000), output)
        .await
        .is_some(),
    ];
    assert_eq!(
        (forked, rounds.lock().unwrap().clone()),
        ([false, false, false, true], vec![false, false, false, true])
    );
}
