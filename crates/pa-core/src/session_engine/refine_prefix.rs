//! Auto-refine on the session's cached prefix (`autoRefine.sharedPrefix`, on by default).
//!
//! An auto-refine round is two model calls: the review that decides whether to refine, and the
//! refinement that plans the harness edits. Each used to build a request of its own (the
//! refiner's system prompt, no tools, and one user message holding a text dump of the
//! conversation), so nothing but the refiner's system prompt could be served from the provider's
//! prompt cache, and every round paid for the conversation again as new input.
//!
//! With the setting on, each call forks the conversation exactly as the main loop last sent it,
//! as the goal judge does (`super::goal_judge`): the session's system prompt, tools, model,
//! thinking level, session identity and request view (context thinning, the spend line), with
//! the cache hints the loop's requests carry. One user message is appended: the refiner's own
//! system prompt as `<refiner_instructions>`, then the prompt the refiner would have sent, whose
//! `<conversation>` section points at the history instead of repeating it
//! ([`crate::refinement::executor::ConversationPlacement::History`]). The provider serves the
//! whole conversation from the cache and only the instructions are new input. The reply format
//! is unchanged, so the review's and the planner's parsers read it as before. The call never
//! enters the session's history and is billed to the session like the standalone call.
//!
//! The standalone request stays the fallback, chosen per round by [`SharedPrefixRefiner::fork`]:
//! the setting is off, the session has no live agent, the round runs on another model or API
//! than the session's (an auxiliary model, a model switched since), or the conversation with the
//! refiner's instructions and output would not fit the model's window. A manual `/refine` keeps
//! the standalone request.

use std::sync::{Arc, Weak};

use pa_agent::agent::Agent;
use pa_agent::agent_loop::{ConvertToLlmFn, TransformContextFn};
use pa_agent::stream::{LlmContext, StreamFn, StreamRequestOptions, ToolDefinition};
use pa_agent::types::{AgentMessage, AssistantContent, Message, UserContent};

use crate::refinement::executor::{ConversationPlacement, RefinerFn};

/// Input the appended instructions may take: the refiner's system prompt, the harness overview,
/// the refinement history and the review's or the run's own instructions.
const INSTRUCTIONS_RESERVE_TOKENS: u64 = 16_384;

/// Counts each auto-refine round by the request it went out as (`true`: the shared prefix),
/// for adoption telemetry.
pub(crate) type RoundObserver = Arc<dyn Fn(bool) + Send + Sync>;

/// The cached-prefix fork for one session's auto-refine rounds. Holds the agent weakly, like the
/// goal judge: a strong edge back would keep a dropped session alive.
pub(crate) struct SharedPrefixRefiner {
    request: super::refine::AutoRefineRequest,
    agent: Weak<Agent>,
    /// The parent's provider function without the semantic-edge wrapper, with the loop's cache
    /// hints: the call carries no request id and leaves the request ledger untouched.
    stream_fn: StreamFn,
    /// The main loop's request view and message conversion, so the forked prefix serializes
    /// exactly as the loop last sent it.
    transform_context: TransformContextFn,
    convert_to_llm: ConvertToLlmFn,
    observer: Option<RoundObserver>,
}

impl SharedPrefixRefiner {
    pub(crate) fn new(
        request: super::refine::AutoRefineRequest,
        agent: Weak<Agent>,
        stream_fn: StreamFn,
        transform_context: TransformContextFn,
        convert_to_llm: ConvertToLlmFn,
        observer: Option<RoundObserver>,
    ) -> Self {
        Self {
            request,
            agent,
            stream_fn,
            transform_context,
            convert_to_llm,
            observer,
        }
    }

    /// The seam a round on `model` that may answer with `output_reserve` tokens sends through,
    /// forked from the session's cached prefix, or `None` when the round falls back to the
    /// standalone request (see the module doc). Counts the round's path either way.
    pub(crate) async fn fork(
        &self,
        model: &pa_types::ai::Model,
        output_reserve: u64,
    ) -> Option<RefinerFn> {
        let fork = self.fork_inner(model, output_reserve).await;
        if let Some(observer) = &self.observer {
            observer(fork.is_some());
        }
        fork
    }

    async fn fork_inner(
        &self,
        model: &pa_types::ai::Model,
        output_reserve: u64,
    ) -> Option<RefinerFn> {
        match self.request {
            super::refine::AutoRefineRequest::SharedPrefix => {}
            super::refine::AutoRefineRequest::Standalone => return None,
        }
        let agent = self.agent.upgrade()?;
        let state = agent.state().await;
        if (
            state.model.provider.as_str(),
            state.model.id.as_str(),
            state.model.api.as_str(),
        ) != (
            model.provider.as_str(),
            model.id.as_str(),
            model.api.as_str(),
        ) {
            return None;
        }
        let mut messages = state.messages.clone();
        // A dangling tool call (a round admitted mid-turn) has no result yet, and providers reject
        // one; the loop's last request ended before that turn, so dropping it keeps the prefix.
        if let Some(AgentMessage::Standard(Message::Assistant(last))) = messages.last() {
            if last
                .content
                .iter()
                .any(|block| matches!(block, AssistantContent::ToolCall(_)))
            {
                messages.pop();
            }
        }
        let window = super::compaction::sizing_window(state.model.context_window);
        let history = history_tokens(&messages);
        if history + INSTRUCTIONS_RESERVE_TOKENS + output_reserve > window {
            return None;
        }
        let stream_fn = Arc::clone(&self.stream_fn);
        let transform_context = Arc::clone(&self.transform_context);
        let convert_to_llm = Arc::clone(&self.convert_to_llm);
        let session_id = agent.session_id().map(str::to_string);
        Some(Box::new(move |request_model, system_prompt, prompt| {
            Box::pin(async move {
                let messages =
                    transform_context(messages, pa_agent::abort::AbortSignal::never()).await?;
                let mut llm_messages = convert_to_llm(messages).await?;
                llm_messages.push(Message::User(pa_agent::types::UserMessage {
                    content: UserContent::Text(shared_prefix_instructions(system_prompt, &prompt)),
                    timestamp: pa_agent::now_ms(),
                }));
                let context = LlmContext {
                    system_prompt: Some(state.system_prompt),
                    messages: llm_messages,
                    tools: state
                        .tools
                        .iter()
                        .map(|tool| ToolDefinition {
                            name: tool.name().to_string(),
                            description: tool.description().to_string(),
                            parameters: tool.parameters().clone(),
                        })
                        .collect(),
                };
                let options = StreamRequestOptions {
                    max_tokens: Some(request_model.max_tokens),
                    reasoning: state.thinking_level,
                    session_id,
                    // Like side questions: never take the session's Codex socket or its
                    // continuation.
                    transport: Some(pa_agent::types::Transport::Sse),
                    ..StreamRequestOptions::default()
                };
                let mut stream = stream_fn(state.model, context, options).await?;
                while stream.next_event().await.is_some() {}
                let reply = stream.result().await?;
                Ok(serde_json::from_value(serde_json::to_value(reply)?)?)
            })
        }))
    }
}

/// About how many tokens `messages` take as a request's history: the newest reply's reported
/// usage, plus a chars/4 estimate of the messages after it.
fn history_tokens(messages: &[AgentMessage]) -> u64 {
    let reported = |message: &AgentMessage| match message {
        AgentMessage::Standard(Message::Assistant(reply)) => {
            let usage = &reply.usage;
            Some(usage.input + usage.cache_read + usage.cache_write + usage.output)
                .filter(|tokens| *tokens > 0)
        }
        AgentMessage::Standard(Message::User(_) | Message::ToolResult(_))
        | AgentMessage::Custom(_) => None,
    };
    let anchor = messages
        .iter()
        .rposition(|message| reported(message).is_some());
    let (base, trailing) = match anchor {
        Some(index) => (
            reported(&messages[index]).unwrap_or(0),
            &messages[index + 1..],
        ),
        None => (0, messages),
    };
    base + trailing
        .iter()
        .map(|message| serde_json::to_string(message).map_or(0, |text| text.len() as u64 / 4))
        .sum::<u64>()
}

/// The one user message a shared-prefix round appends: the refiner's system prompt, then the
/// prompt it would have sent.
pub(crate) fn shared_prefix_instructions(system_prompt: &str, prompt: &str) -> String {
    format!("<refiner_instructions>\n{system_prompt}\n</refiner_instructions>\n\n{prompt}")
}

/// The placement and seam of one auto-refine call: the shared fork when it applies, else
/// `standalone`.
pub(crate) async fn round_refiner(
    shared: Option<&SharedPrefixRefiner>,
    model: &pa_types::ai::Model,
    output_reserve: u64,
    standalone: impl std::future::Future<Output = anyhow::Result<RefinerFn>>,
) -> anyhow::Result<(ConversationPlacement, RefinerFn)> {
    let fork = match shared {
        Some(shared) => shared.fork(model, output_reserve).await,
        None => None,
    };
    match fork {
        Some(fork) => Ok((ConversationPlacement::History, fork)),
        None => Ok((ConversationPlacement::Prompt, standalone.await?)),
    }
}

#[cfg(test)]
mod tests;
