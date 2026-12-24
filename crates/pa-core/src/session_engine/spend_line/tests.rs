use super::*;
use pa_agent::types::{
    AfterToolCallContext, AgentContext, AgentToolResult, AssistantMessage, StopReason, ToolCall,
    ToolResultMessage, Usage,
};

fn user(timestamp: i64) -> AgentMessage {
    serde_json::from_value(serde_json::json!({
        "role": "user", "content": "fix it", "timestamp": timestamp
    }))
    .unwrap()
}

fn calling(name: &str, calls: usize, prompt_tokens: u64) -> AssistantMessage {
    AssistantMessage {
        content: (0..calls)
            .map(|index| {
                AssistantContent::ToolCall(ToolCall {
                    id: format!("c{index}"),
                    name: name.to_string(),
                    arguments: serde_json::json!({ "code": "(+ 1 1)" }),
                    thought_signature: None,
                })
            })
            .collect(),
        api: String::new(),
        provider: "p".to_string(),
        model: "m".to_string(),
        response_model: None,
        response_id: None,
        diagnostics: None,
        usage: Usage {
            input: prompt_tokens,
            ..Usage::zero()
        },
        stop_reason: StopReason::ToolUse,
        stop_reason_raw: None,
        error_message: None,
        timestamp: 0,
    }
}

fn result(tool: &str, timestamp: i64) -> AgentMessage {
    AgentMessage::Standard(Message::ToolResult(ToolResultMessage {
        tool_call_id: "c0".to_string(),
        tool_name: tool.to_string(),
        content: vec![ToolResultContent::text("2")],
        details: None,
        is_error: false,
        timestamp,
    }))
}

/// In the request view each `eval` result ends with its turn's spend at its arrival, counted
/// from the last user message before it, and another tool's result is left alone. The lines come
/// from the stored history alone, so a later request renders them in the same bytes.
#[test]
fn each_eval_result_carries_its_turns_spend_at_its_arrival() {
    let stored = vec![
        user(1_000),
        AgentMessage::from(calling("eval", 2, 41_000)),
        result("eval", 43_000),
        result("read", 44_000),
        AgentMessage::from(calling("eval", 1, 52_000)),
        result("eval", 135_000),
        user(4_000_000),
        AgentMessage::from(calling("eval", 1, 0)),
        result("eval", 4_000_500),
    ];
    let viewed = with_spend_lines(stored.clone(), 100_000);
    let lines: Vec<Vec<String>> = viewed
        .iter()
        .filter_map(|message| match message {
            AgentMessage::Standard(Message::ToolResult(result)) => Some(
                result
                    .content
                    .iter()
                    .map(|block| match block {
                        ToolResultContent::Text(text) => text.text.clone(),
                        ToolResultContent::Image(_) => "<image>".to_string(),
                    })
                    .collect(),
            ),
            _ => None,
        })
        .collect();
    assert_eq!(
        (lines, with_spend_lines(stored, 100_000) == viewed),
        (
            vec![
                vec![
                    "2".to_string(),
                    "[spend] 42s since the request · 1 model request · 2 tool calls · context 41%"
                        .to_string(),
                ],
                vec!["2".to_string()],
                vec![
                    "2".to_string(),
                    "[spend] 2m14s since the request · 2 model requests · 3 tool calls · context 52%"
                        .to_string(),
                ],
                vec![
                    "2".to_string(),
                    "[spend] 0s since the request · 1 model request · 1 tool call".to_string(),
                ],
            ],
            true,
        )
    );
}

/// What the budget hook returns for `tool` called as the newest of `calls` calls this turn.
async fn budgeted(tool: &str, calls: usize) -> Option<AfterToolCallResult> {
    let current = calling(tool, calls, 0);
    let call = current.tool_calls()[0].clone();
    let line = SpendLine {
        enabled: true,
        max_calls_per_turn: Some(3),
    };
    line.budget_hook(None).expect("a budget is set")(
        AfterToolCallContext {
            assistant_message: current.clone(),
            args: call.arguments.clone(),
            tool_call: call,
            result: AgentToolResult::text("2"),
            is_error: false,
            context: AgentContext {
                system_prompt: String::new(),
                messages: vec![user(1), AgentMessage::from(current)],
                tools: Vec::new(),
            },
        },
        pa_agent::abort::AbortSignal::never(),
    )
    .await
    .unwrap()
}

/// The `eval` call that reaches the turn budget says so, ends the turn and marks its result; one
/// under it, and another tool's call, are left alone.
#[tokio::test]
async fn the_budget_ends_the_turn_at_the_call_that_reaches_it() {
    let reached = budgeted("eval", 3).await.expect("the budget is reached");
    assert_eq!(
        (
            budgeted("eval", 2).await.is_none(),
            budgeted("read", 3).await.is_none(),
            reached.content,
            reached.details,
            reached.terminate,
        ),
        (
            true,
            true,
            Some(vec![
                ToolResultContent::text("2"),
                ToolResultContent::text(
                    "[spend] the turn's budget of 3 tool calls is spent: the turn ends here. Give the user what you have and what is left."
                ),
            ]),
            Some(serde_json::json!({ "turnBudgetStop": true })),
            Some(true),
        )
    );
}
