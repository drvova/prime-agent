//! Records what this crate answers for `odin/agent/testdata/scenarios.json`
//! into `golden.json` beside it, the reference the Odin port is tested
//! against: `cargo run -p pa-agent --example record_golden`.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use pa_agent::abort::AbortSignal;
use pa_agent::agent::{Agent, AgentInitialState, AgentOptions, QueueMode};
use pa_agent::agent_loop::ToolStart;
use pa_agent::scripted::{
    stream_failure_steps, text_turn_steps, tool_call_turn_steps, ScriptStep, ScriptedProvider,
    ScriptedTurn,
};
use pa_agent::stream::{AssistantMessageEvent, StreamFn};
use pa_agent::types::{
    AfterToolCallResult, AgentEvent, AgentMessage, AgentTool, AgentToolResult,
    AgentToolUpdateCallback, BeforeToolCallResult, Model, StopReason, ToolExecutionMode,
    ToolResultContent, UsageCost,
};
use serde_json::{json, Value};

const DIR: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../../odin/agent/testdata/");

fn model() -> Model {
    Model {
        id: "test-model".into(),
        name: "Test Model".into(),
        api: "test-api".into(),
        provider: "test-provider".into(),
        base_url: String::new(),
        reasoning: false,
        cost: UsageCost::default(),
        context_window: 100_000,
        max_tokens: 4_096,
        max_tokens_explicit: false,
    }
}

struct Tool {
    name: &'static str,
    schema: Value,
}

fn tool(name: &str) -> Arc<dyn AgentTool> {
    let name = ["echo", "bad_tool", "stop_tool", "chatty", "cell", "prep"]
        .into_iter()
        .find(|known| *known == name)
        .expect("a known tool");
    let schema = if name == "stop_tool" {
        json!({ "type": "object", "properties": {} })
    } else {
        json!({
            "type": "object",
            "properties": { "text": { "type": "string" }, "delayMs": { "type": "integer" } },
            "required": ["text"],
        })
    };
    Arc::new(Tool { name, schema })
}

impl AgentTool for Tool {
    fn name(&self) -> &str {
        self.name
    }
    fn description(&self) -> &'static str {
        "A golden tool."
    }
    fn parameters(&self) -> &Value {
        &self.schema
    }
    fn prepare_arguments(&self, args: &Value) -> Option<Value> {
        (self.name == "prep").then(|| json!({ "text": args }))
    }
    fn accepts_alias(&self, name: &str) -> bool {
        self.name == "echo" && name == "old_echo"
    }
    fn execution_mode(&self) -> Option<ToolExecutionMode> {
        (self.name == "cell").then_some(ToolExecutionMode::Sequential)
    }
    fn execute(
        self: Arc<Self>,
        _id: String,
        params: Value,
        _signal: AbortSignal,
        on_update: AgentToolUpdateCallback,
    ) -> pa_agent::BoxFut<'static, anyhow::Result<AgentToolResult>> {
        Box::pin(async move {
            if let Some(ms) = params["delayMs"].as_u64() {
                tokio::time::sleep(Duration::from_millis(ms)).await;
            }
            let text = params["text"].as_str().unwrap_or_default();
            match self.name {
                "bad_tool" => anyhow::bail!("boom from {}", self.name),
                "stop_tool" => {
                    let mut result = AgentToolResult::text("stopping");
                    result.terminate = Some(true);
                    return Ok(result);
                }
                "chatty" => {
                    on_update(AgentToolResult::text("one"));
                    on_update(AgentToolResult::text("two"));
                }
                _ => {}
            }
            Ok(AgentToolResult::text(format!("{}:{text}", self.name)))
        })
    }
}

/// Clock readings are not behaviour: they read 0.
fn settle(value: &mut Value) {
    match value {
        Value::Object(map) => {
            for (key, value) in map.iter_mut() {
                if matches!(key.as_str(), "timestamp" | "durationMs") {
                    *value = json!(0);
                }
                settle(value);
            }
        }
        Value::Array(items) => items.iter_mut().for_each(settle),
        _ => {}
    }
}

fn update_kind(event: &AssistantMessageEvent) -> &'static str {
    match event {
        AssistantMessageEvent::Start { .. } => "start",
        AssistantMessageEvent::TextStart { .. } => "textStart",
        AssistantMessageEvent::TextDelta { .. } => "textDelta",
        AssistantMessageEvent::TextEnd { .. } => "textEnd",
        AssistantMessageEvent::ThinkingStart { .. } => "thinkingStart",
        AssistantMessageEvent::ThinkingDelta { .. } => "thinkingDelta",
        AssistantMessageEvent::ThinkingEnd { .. } => "thinkingEnd",
        AssistantMessageEvent::ToolCallStart { .. } => "toolCallStart",
        AssistantMessageEvent::ToolCallDelta { .. } => "toolCallDelta",
        AssistantMessageEvent::ToolCallEnd { .. } => "toolCallEnd",
        AssistantMessageEvent::Done { .. } => "done",
        AssistantMessageEvent::Error { .. } => "error",
    }
}

fn event_json(event: &AgentEvent) -> Value {
    let mut value = match event {
        AgentEvent::AgentStart => json!({ "type": "agentStart" }),
        AgentEvent::AgentEnd { messages } => json!({ "type": "agentEnd", "messages": messages }),
        AgentEvent::TurnStart => json!({ "type": "turnStart" }),
        AgentEvent::TurnEnd {
            message,
            tool_results,
        } => json!({ "type": "turnEnd", "message": message, "toolResults": tool_results }),
        AgentEvent::MessageStart { message } => {
            json!({ "type": "messageStart", "message": message })
        }
        AgentEvent::MessageUpdate {
            message,
            assistant_message_event,
        } => {
            json!({ "type": "messageUpdate", "message": message.as_ref(), "update": update_kind(assistant_message_event) })
        }
        AgentEvent::MessageEnd { message } => json!({ "type": "messageEnd", "message": message }),
        AgentEvent::ToolExecutionStart {
            tool_call_id,
            tool_name,
            args,
        } => {
            json!({ "type": "toolExecutionStart", "toolCallId": tool_call_id, "toolName": tool_name, "args": args })
        }
        AgentEvent::ToolExecutionProgress { .. } => unreachable!("no call outlives a minute"),
        AgentEvent::ToolExecutionUpdate {
            tool_call_id,
            tool_name,
            args,
            partial_result,
        } => {
            json!({ "type": "toolExecutionUpdate", "toolCallId": tool_call_id, "toolName": tool_name, "args": args, "partialResult": partial_result })
        }
        AgentEvent::ToolExecutionEnd {
            tool_call_id,
            tool_name,
            result,
            is_error,
        } => {
            json!({ "type": "toolExecutionEnd", "toolCallId": tool_call_id, "toolName": tool_name, "result": result, "isError": is_error })
        }
    };
    settle(&mut value);
    value
}

fn scripted_turn(turn: &Value) -> ScriptedTurn {
    let model = model();
    if let Some(message) = turn["failStart"].as_str() {
        return ScriptedTurn::FailStart(message.into());
    }
    if let Some(failure) = turn["failure"].as_array() {
        return ScriptedTurn::Events(stream_failure_steps(
            &model,
            failure[0].as_str().unwrap(),
            failure[1].as_str().unwrap(),
        ));
    }
    let Some(calls) = turn["calls"].as_array() else {
        return ScriptedTurn::Events(text_turn_steps(&model, turn["text"].as_str().unwrap()));
    };
    let calls = calls
        .iter()
        .map(|call| {
            (
                call[0].as_str().unwrap(),
                call[1].as_str().unwrap(),
                call[2].clone(),
            )
        })
        .collect();
    let mut steps = tool_call_turn_steps(&model, turn["text"].as_str(), calls);
    let Some(ScriptStep::Event(last)) = steps.pop() else {
        panic!("a terminal event");
    };
    let AssistantMessageEvent::Done {
        mut reason,
        mut message,
    } = *last
    else {
        panic!("a done event");
    };
    if let Some(ms) = turn["tailMs"].as_u64() {
        steps.push(ScriptStep::SleepMs(ms));
    }
    if turn["length"] == json!(true) {
        reason = StopReason::Length;
        message.stop_reason = StopReason::Length;
    }
    let last = if let Some(error) = turn["error"].as_str() {
        message.stop_reason = StopReason::Error;
        message.error_message = Some(error.into());
        AssistantMessageEvent::Error {
            reason: StopReason::Error,
            error: message,
        }
    } else {
        AssistantMessageEvent::Done { reason, message }
    };
    steps.push(ScriptStep::Event(Box::new(last)));
    ScriptedTurn::Events(steps)
}

fn strings(value: &Value) -> Vec<String> {
    value
        .as_array()
        .map_or_default(|items| items.iter().map(|v| v.as_str().unwrap().into()).collect())
}

/// The tools, modes and hooks a scenario names.
fn options_of(scenario: &Value, stream_fn: StreamFn) -> AgentOptions {
    let mut options = AgentOptions {
        initial_state: AgentInitialState {
            system_prompt: Some("system".into()),
            model: Some(model()),
            tools: Some(
                strings(&scenario["tools"])
                    .iter()
                    .map(|n| tool(n))
                    .collect(),
            ),
            ..Default::default()
        },
        stream_fn: Some(stream_fn),
        ..Default::default()
    };
    if scenario["sequential"] == json!(true) {
        options.tool_execution = Some(ToolExecutionMode::Sequential);
    }
    if scenario["early"] == json!(true) {
        options.tool_start = ToolStart::AtBlockEnd { started: None };
    }
    if scenario["queueAll"] == json!(true) {
        options.steering_mode = Some(QueueMode::All);
        options.follow_up_mode = Some(QueueMode::All);
    }
    if let Some(block) = scenario.get("block") {
        let reason = block.as_str().map(String::from);
        options.before_tool_call = Some(Arc::new(move |_, _| {
            let reason = reason.clone();
            Box::pin(async move {
                Ok(Some(BeforeToolCallResult {
                    block: true,
                    reason,
                }))
            })
        }));
    }
    if let Some(after) = scenario.get("after").cloned() {
        options.after_tool_call = Some(Arc::new(move |_, _| {
            let after = after.clone();
            Box::pin(async move {
                if let Some(message) = after["fail"].as_str() {
                    anyhow::bail!("{message}");
                }
                Ok(Some(AfterToolCallResult {
                    content: after["text"]
                        .as_str()
                        .map(|text| vec![ToolResultContent::text(text)]),
                    details: after.get("details").cloned(),
                    is_error: after["isError"].as_bool(),
                    terminate: after["terminate"].as_bool(),
                }))
            })
        }));
    }
    let continuations = Arc::new(Mutex::new(strings(&scenario["continuations"])));
    options.get_continuation_messages = Some(Arc::new(move |_, _| {
        let continuations = Arc::clone(&continuations);
        Box::pin(async move {
            let mut left = continuations.lock().unwrap();
            if left.is_empty() {
                return Ok(Vec::new());
            }
            Ok(vec![AgentMessage::user(left.remove(0))])
        })
    }));
    let completed = Arc::new(AtomicUsize::new(0));
    let stop_after = scenario["stopAfterAfter"].as_u64();
    let counted = Arc::clone(&completed);
    options.should_stop_after_turn = Some(Arc::new(move |_| {
        let done = counted.fetch_add(1, Ordering::SeqCst) as u64 + 1;
        Box::pin(async move { Ok(stop_after.is_some_and(|limit| done >= limit)) })
    }));
    let stop_before = scenario["stopBeforeAfter"].as_u64();
    options.should_stop_before_turn = Some(Arc::new(move || {
        stop_before.is_some_and(|limit| completed.load(Ordering::SeqCst) as u64 >= limit)
    }));
    options
}

async fn run(scenario: &Value) -> Value {
    let provider = Arc::new(ScriptedProvider::new(model()));
    for turn in scenario["turns"].as_array().unwrap() {
        provider.push_turn(scripted_turn(turn));
    }
    let agent = Agent::new(options_of(scenario, provider.stream_fn()));
    let events = Arc::new(Mutex::new(Vec::new()));
    let log = Arc::clone(&events);
    agent
        .subscribe(move |event, _| {
            log.lock().unwrap().push(event_json(&event));
            Box::pin(async { Ok(()) })
        })
        .await;
    for text in strings(&scenario["steer"]) {
        agent.steer(AgentMessage::user(text));
    }
    for text in strings(&scenario["followUp"]) {
        agent.follow_up(AgentMessage::user(text));
    }
    let result = agent.prompt(scenario["prompt"].as_str().unwrap()).await;
    let state = agent.state().await;
    let requests: Vec<Value> = provider
        .calls()
        .iter()
        .map(|call| {
            let mut messages = serde_json::to_value(&call.messages).unwrap();
            settle(&mut messages);
            json!({
                "systemPrompt": call.system_prompt,
                "messages": messages,
                "tools": call.tools.iter().map(|t| t.name.clone()).collect::<Vec<_>>(),
            })
        })
        .collect();
    let mut messages = serde_json::to_value(&state.messages).unwrap();
    settle(&mut messages);
    json!({
        "name": scenario["name"],
        "error": result.err().map(|error| format!("{error:#}")),
        "events": *events.lock().unwrap(),
        "requests": requests,
        "state": { "messages": messages, "errorMessage": state.error_message },
    })
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let input: Value = serde_json::from_slice(&std::fs::read(format!("{DIR}scenarios.json"))?)?;
    let parsed: Vec<Value> = strings(&input["json"])
        .iter()
        .map(|text| match serde_json::from_str::<Value>(text) {
            Ok(value) => json!([
                value.to_string(),
                serde_json::to_string_pretty(&value).unwrap()
            ]),
            Err(_) => Value::Null,
        })
        .collect();
    let messages: Vec<Value> = strings(&input["messages"])
        .iter()
        .map(|text| match serde_json::from_str::<AgentMessage>(text) {
            Ok(message) => json!(serde_json::to_string(&message).unwrap()),
            Err(_) => Value::Null,
        })
        .collect();
    let validation: Vec<Value> = input["validation"]
        .as_array()
        .unwrap()
        .iter()
        .map(|case| {
            match pa_agent::validation::validate_tool_arguments("t", &case["schema"], &case["args"])
            {
                Ok(args) => json!({ "ok": args.to_string() }),
                Err(message) => json!({ "err": message }),
            }
        })
        .collect();
    let mut scenarios = Vec::new();
    for scenario in input["scenarios"].as_array().unwrap() {
        scenarios.push(run(scenario).await);
    }
    // One case a line, so a changed answer reads as a changed line.
    let section = |name: &str, cases: &[Value]| {
        let lines: Vec<String> = cases.iter().map(Value::to_string).collect();
        format!("\"{name}\":[\n{}\n]", lines.join(",\n"))
    };
    let golden = [
        section("json", &parsed),
        section("messages", &messages),
        section("validation", &validation),
        section("scenarios", &scenarios),
    ];
    std::fs::write(
        format!("{DIR}golden.json"),
        format!("{{\n{}\n}}\n", golden.join(",\n")),
    )?;
    Ok(())
}
