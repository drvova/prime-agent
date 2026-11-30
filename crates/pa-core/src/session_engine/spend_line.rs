//! The spend line: in the request the model reads, each `eval` result ends with one line saying
//! what its turn had spent when it came back,
//! `[spend] 2m14s since the request · 7 model requests · 12 tool calls · context 41%`, so the
//! model sees its elapsed time and context fill mid-turn instead of only in the system prompt.
//! With `spendLine.maxCallsPerTurn` set, the result whose call reaches that many tool calls in
//! one turn also says the budget is spent and ends the turn there
//! ([`super::run_metrics::TURN_BUDGET_STOP_DETAIL`]: the run ends as `turn_budget`).
//!
//! The line is added to the request view only, beside context thinning: the stored transcript,
//! what clients show and what the loop guard compares stay as the tool returned them. It is
//! computed from the stored history alone (the result's and the turn's timestamps, the requests
//! and tool calls between them, and the context the request before the result reported), so every
//! request renders an earlier result's line in the same bytes and the prompt cache holds.
//!
//! Adapted from Nodecode's spend line and turn budget (`src/engine/meter.lisp`, MIT), which also
//! renders into the model's copy only. A turn is counted from the conversation's last user
//! message before the result.

use std::sync::Arc;

use pa_agent::agent_loop::{AfterToolCallFn, TransformContextFn};
use pa_agent::types::{
    AfterToolCallResult, AgentMessage, AssistantContent, Message, TextContent, ToolResultContent,
};
use serde_json::Value;

use crate::kernel::spill::OutputBudget;
use crate::settings::types::SpendLineSettings;

/// The start of every spend line.
const SPEND_TAG: &str = "[spend]";

/// The resolved `spendLine` settings.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct SpendLine {
    enabled: bool,
    max_calls_per_turn: Option<u64>,
}

impl SpendLine {
    /// Resolve the settings document's `spendLine` block; unset fields take their defaults (on,
    /// no budget).
    pub(crate) fn resolve(raw: Option<&SpendLineSettings>) -> Self {
        Self {
            enabled: raw.and_then(|raw| raw.enabled).unwrap_or(true),
            max_calls_per_turn: raw
                .and_then(|raw| raw.max_calls_per_turn)
                .filter(|calls| *calls > 0),
        }
    }

    /// The request-view transform that runs `inner` and then ends each `eval` result with its
    /// spend line, its context fill over the window `budget` holds for the request (the thinning
    /// transform publishes it); `inner` alone when the line is off.
    pub(crate) fn view(
        self,
        inner: TransformContextFn,
        budget: OutputBudget,
    ) -> TransformContextFn {
        if !self.enabled {
            return inner;
        }
        Arc::new(move |messages, signal| {
            let viewed = inner(messages, signal);
            let budget = budget.clone();
            Box::pin(async move { Ok(with_spend_lines(viewed.await?, budget.window_tokens())) })
        })
    }

    /// The after-tool-call hook that runs `next` and then ends the turn at the `eval` call that
    /// reaches `spendLine.maxCallsPerTurn`; `next` alone without a budget.
    pub(crate) fn budget_hook(self, next: Option<AfterToolCallFn>) -> Option<AfterToolCallFn> {
        let Some(max_calls) = self.max_calls_per_turn else {
            return next;
        };
        Some(Arc::new(move |call, signal| {
            let calls = if pa_types::ai::is_kernel_tool_name(&call.tool_call.name) {
                Tally::before(&call.context.messages, call.context.messages.len()).tool_calls
            } else {
                0
            };
            let content = call.result.content.clone();
            let details = call.result.details.clone();
            let earlier = next.as_ref().map(|next| next(call, signal));
            Box::pin(async move {
                let earlier = match earlier {
                    Some(earlier) => earlier.await?,
                    None => None,
                };
                if calls < max_calls {
                    return Ok(earlier);
                }
                let mut result = earlier.unwrap_or(AfterToolCallResult {
                    content: None,
                    details: None,
                    is_error: None,
                    terminate: None,
                });
                let mut content = result.content.take().unwrap_or(content);
                content.push(text(format!(
                    "{SPEND_TAG} the turn's budget of {max_calls} tool calls is spent: the turn ends here. Give the user what you have and what is left."
                )));
                let mut details = result.details.take().unwrap_or(details);
                let stop = super::run_metrics::TURN_BUDGET_STOP_DETAIL.to_string();
                match &mut details {
                    Value::Object(fields) => {
                        fields.insert(stop, Value::Bool(true));
                    }
                    other => *other = serde_json::json!({ stop: true }),
                }
                result.content = Some(content);
                result.details = Some(details);
                result.terminate = Some(true);
                Ok(Some(result))
            })
        }))
    }
}

fn text(text: String) -> ToolResultContent {
    ToolResultContent::Text(TextContent {
        text,
        text_signature: None,
    })
}

/// `messages` with each `eval` result ending in the spend line of its turn at its arrival, for a
/// model with `window` tokens (0: unknown, the fill is left out).
fn with_spend_lines(mut messages: Vec<AgentMessage>, window: u64) -> Vec<AgentMessage> {
    for at in 0..messages.len() {
        let AgentMessage::Standard(Message::ToolResult(result)) = &messages[at] else {
            continue;
        };
        if !pa_types::ai::is_kernel_tool_name(&result.tool_name) {
            continue;
        }
        let line = Tally::before(&messages, at).line(result.timestamp, window);
        if let AgentMessage::Standard(Message::ToolResult(result)) = &mut messages[at] {
            result.content.push(text(line));
        }
    }
    messages
}

/// What a turn had spent before one point in the conversation: since the last user message
/// before it, when that was sent, the model requests and tool calls after it, and the prompt
/// tokens the newest of those requests reported.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Tally {
    started_ms: i64,
    requests: u64,
    tool_calls: u64,
    prompt_tokens: u64,
}

impl Tally {
    /// The tally of the turn `messages[..end]` closes.
    fn before(messages: &[AgentMessage], end: usize) -> Self {
        let mut tally = Self {
            started_ms: 0,
            requests: 0,
            tool_calls: 0,
            prompt_tokens: 0,
        };
        for message in messages[..end].iter().rev() {
            match message {
                AgentMessage::Standard(Message::User(user)) => {
                    tally.started_ms = user.timestamp;
                    break;
                }
                AgentMessage::Standard(Message::Assistant(assistant)) => {
                    if tally.requests == 0 {
                        let usage = &assistant.usage;
                        tally.prompt_tokens = usage.input + usage.cache_read + usage.cache_write;
                    }
                    tally.requests += 1;
                    tally.tool_calls += assistant
                        .content
                        .iter()
                        .filter(|block| matches!(block, AssistantContent::ToolCall(_)))
                        .count() as u64;
                }
                AgentMessage::Standard(Message::ToolResult(_)) | AgentMessage::Custom(_) => {}
            }
        }
        tally
    }

    /// The spend line of a result that arrived at `arrived_ms`, for a model with `window` tokens;
    /// a part whose numbers are unknown (an unstamped message, a request that reported no usage,
    /// an unknown window) is left out.
    fn line(&self, arrived_ms: i64, window: u64) -> String {
        let mut parts = Vec::with_capacity(4);
        if self.started_ms > 0 && arrived_ms >= self.started_ms {
            parts.push(format!(
                "{} since the request",
                elapsed(arrived_ms - self.started_ms)
            ));
        }
        parts.push(plural(self.requests, "model request"));
        parts.push(plural(self.tool_calls, "tool call"));
        if window > 0 && self.prompt_tokens > 0 {
            parts.push(format!("context {}%", self.prompt_tokens * 100 / window));
        }
        format!("{SPEND_TAG} {}", parts.join(" · "))
    }
}

fn plural(count: u64, noun: &str) -> String {
    if count == 1 {
        format!("1 {noun}")
    } else {
        format!("{count} {noun}s")
    }
}

/// `ms` as `42s`, `2m14s` or `1h05m`.
fn elapsed(ms: i64) -> String {
    let seconds = ms / 1000;
    match seconds {
        ..60 => format!("{seconds}s"),
        60..3600 => format!("{}m{:02}s", seconds / 60, seconds % 60),
        _ => format!("{}h{:02}m", seconds / 3600, seconds % 3600 / 60),
    }
}

#[cfg(test)]
mod tests;
