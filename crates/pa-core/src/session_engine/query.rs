//! `rlm.query(prompt, *, context=None)`: one stateless sub-model call by the session's own
//! model, asked from inside a running cell (the RLM paper's sub-LM call over a variable). The
//! model writes a loop over chunks of a large text and asks a question of each, without spawning
//! a session per chunk: `(par-map (lambda (chunk) (rlm-query "..." context: chunk)) chunks)`, or a
//! plain `map` of `rlm-query`, runs them together (`kernel::scheme::scheduler`).
//!
//! A query is one standalone request: a fixed instruction, the caller's `context` and its
//! `prompt`; no tools and no conversation, so it neither grows the transcript nor touches the
//! main loop's cached prefix. Only its answer re-enters the cell. It runs on the session's model
//! at the session's thinking level, through the session's cost gate (`costLimits`: a capped
//! session's query is refused before it is sent, and the refusal is the cell's error) and the
//! provider's admission, which bounds a provider's concurrent requests. Each call is billed as a
//! `model_usage` row (source `query`).
//!
//! `model:` (a `"provider/model"` selector) asks another signed-in model instead
//! ([`ModelRoute`]): the settings' `allowedModels` admit it, its request auth resolves through
//! the session's credential pin, and it goes through the same cost gate.

use std::path::PathBuf;
use std::sync::{Arc, OnceLock, Weak};
use std::time::Duration;

use anyhow::{anyhow, bail, Context as _};
use pa_agent::agent::Agent;
use pa_agent::stream::{LlmContext, StreamFn, StreamRequestOptions};
use pa_agent::types::{AssistantContent, Message, StopReason, UserContent, UserMessage};
use serde_json::{json, Value};

use super::cost_limits::CostGate;
use super::model_usage::ModelUsage;
use super::provider_adapter::{json_round_trip, switchable_stream_fn, ProviderTarget};
use super::rlm_usage::RlmChildUsageStore;
use crate::kernel::shared::{host_handler, HostRequestHandlers};
use crate::session::manager::SessionManager;

/// The host request the kernel's `rlm-query` sends.
pub(crate) const QUERY_REQUEST_TYPE: &str = "rlm.query";
/// Wall-clock cap of one query; past it the cell gets the timeout as its error.
pub(crate) const QUERY_TIMEOUT: Duration = Duration::from_secs(300);
/// The `model_usage` source of a query.
const QUERY_USAGE_SOURCE: &str = "query";
/// The longest prompt and context a query takes, in characters.
const PROMPT_CHARS_MAX: usize = 20_000;
const CONTEXT_CHARS_MAX: usize = 400_000;
/// The most output tokens a query may ask for, and its default.
const MAX_TOKENS_MAX: u64 = 32_000;
const MAX_TOKENS_DEFAULT: u64 = 4_000;

/// What a large cell result's reader is asked, and the most it may write.
const SUMMARY_PROMPT: &str =
    "The context is the result of a code cell an agent ran, too large for \
the agent to read whole. Summarize it for the agent: what it is, the facts, numbers, names, paths \
and errors the agent most likely needs, and anything that looks wrong or unexpected. Quote exact \
values; do not guess past the text.";
const SUMMARY_MAX_TOKENS: u64 = 2_000;

const QUERY_INSTRUCTION: &str = "You answer one question for a program an agent is running. \
The question may come with context to read. Answer from the context and the question alone, \
directly and completely, with no preamble.";

/// What one `rlm.query` call came to, for telemetry (counts only).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum QueryFact {
    /// The model answered.
    Answered,
    /// The call failed (refused by a spending cap, a provider error, a timeout).
    Failed,
    /// The call named a model of its own (`model:`), heard beside its outcome.
    OtherModel,
}

/// Resolves a query's `model:` selector to the model it asks and the cost-gated stream that
/// sends to it, or why it cannot (not signed in, outside `allowedModels`, no request auth).
pub(crate) type ModelRoute = Arc<
    dyn Fn(
            String,
        ) -> futures::future::BoxFuture<
            'static,
            anyhow::Result<(pa_agent::types::Model, StreamFn)>,
        > + Send
        + Sync,
>;

/// Hears each query's outcome (session telemetry).
pub(crate) type QueryObserver = Arc<dyn Fn(QueryFact) + Send + Sync>;

/// One parsed `rlm.query` request.
#[derive(Debug, Clone, PartialEq, Eq)]
struct QueryRequest {
    prompt: String,
    context: Option<String>,
    max_tokens: u64,
    /// `model:`: another model's selector; `None` asks the session's.
    model: Option<String>,
}

/// The session's querier: its agent (weakly, as the decider), the cost-gated provider function,
/// and where the call's usage is billed.
pub(crate) struct Querier {
    agent: Weak<Agent>,
    stream_fn: StreamFn,
    usage_store: Arc<dyn RlmChildUsageStore>,
    timeout: Duration,
    /// Where a `model:` query goes; `None` refuses one.
    route: Option<ModelRoute>,
}

impl Querier {
    #[must_use]
    pub(crate) fn new(
        agent: Weak<Agent>,
        stream_fn: StreamFn,
        usage_store: Arc<dyn RlmChildUsageStore>,
    ) -> Self {
        Self {
            agent,
            stream_fn,
            usage_store,
            timeout: QUERY_TIMEOUT,
            route: None,
        }
    }

    /// The querier sending a `model:` query through `route`.
    #[must_use]
    pub(crate) fn with_route(self, route: ModelRoute) -> Self {
        Self {
            route: Some(route),
            ..self
        }
    }

    /// One provider call answering `request`; its usage is billed to the session whatever the
    /// answer.
    #[tracing::instrument(name = "rlm_query", skip_all)]
    async fn query(&self, request: &QueryRequest) -> anyhow::Result<String> {
        let agent = self
            .agent
            .upgrade()
            .ok_or_else(|| anyhow!("rlm.query: the session is closed"))?;
        let state = agent.state().await;
        let prompt = match request.context.as_deref() {
            Some(context) => format!("Context:\n{context}\n\nQuestion: {}", request.prompt),
            None => request.prompt.clone(),
        };
        let context = LlmContext {
            system_prompt: Some(QUERY_INSTRUCTION.to_string()),
            messages: vec![Message::User(UserMessage {
                content: UserContent::Text(prompt),
                timestamp: pa_agent::now_ms(),
            })],
            tools: Vec::new(),
        };
        let options = StreamRequestOptions {
            max_tokens: Some(request.max_tokens),
            reasoning: state.thinking_level,
            session_id: agent.session_id().map(str::to_string),
            // Like the decider: never the session's socket or its continuation.
            transport: Some(pa_agent::types::Transport::Sse),
            ..StreamRequestOptions::default()
        };
        let (model, stream_fn) = match &request.model {
            None => (state.model, Arc::clone(&self.stream_fn)),
            Some(selector) => {
                let route = self
                    .route
                    .as_ref()
                    .ok_or_else(|| anyhow!("rlm.query: model: is not available in this session"))?;
                route(selector.clone())
                    .await
                    .map_err(|error| anyhow!("rlm.query: {error:#}"))?
            }
        };
        let call = async {
            let mut stream = stream_fn(model, context, options).await?;
            while stream.next_event().await.is_some() {}
            stream.result().await
        };
        let reply = tokio::time::timeout(self.timeout, call)
            .await
            .map_err(|_| {
                anyhow!(
                    "rlm.query: the model did not answer within {:?}",
                    self.timeout
                )
            })?
            .map_err(|error| anyhow!("rlm.query: {error:#}"))?;
        let usage = serde_json::to_value(&reply.usage)
            .and_then(serde_json::from_value::<pa_types::ai::Usage>)
            .ok()
            .and_then(|usage| {
                ModelUsage::new(QUERY_USAGE_SOURCE, &reply.provider, &reply.model, usage)
            });
        if let Some(usage) = usage {
            let session_id = agent.session_id().unwrap_or_default().to_string();
            if let Err(error) = self.usage_store.append_model_usage(session_id, usage).await {
                tracing::warn!("rlm.query usage row not persisted: {error}");
            }
        }
        if reply.stop_reason == StopReason::Error {
            bail!("rlm.query: {}", reply.error_message.unwrap_or_default());
        }
        Ok(reply
            .content
            .iter()
            .filter_map(|block| match block {
                AssistantContent::Text(text) => Some(text.text.as_str()),
                AssistantContent::Thinking(_) | AssistantContent::ToolCall(_) => None,
            })
            .collect())
    }
}

/// The `rlm.query` host side of one session: the late-bound querier (the handler registers
/// before the agent exists) and the telemetry observer.
#[derive(Default)]
pub(crate) struct QueryHost {
    querier: OnceLock<Querier>,
    observer: Option<QueryObserver>,
}

impl QueryHost {
    pub(crate) fn new(observer: Option<QueryObserver>) -> Self {
        Self {
            observer,
            ..Self::default()
        }
    }

    /// Bind the session's querier (the engine, once its agent exists). A second bind is ignored.
    pub(crate) fn bind(&self, querier: Querier) {
        let _ = self.querier.set(querier);
    }

    /// Answer one `rlm.query` request: `{text}`.
    async fn answer(&self, data: &Value) -> anyhow::Result<Value> {
        let request = parse_request(data)?;
        if let (Some(_), Some(observer)) = (&request.model, &self.observer) {
            observer(QueryFact::OtherModel);
        }
        let querier = self
            .querier
            .get()
            .ok_or_else(|| anyhow!("rlm.query is not available in this session yet"))?;
        let answered = querier.query(&request).await;
        if let Some(observer) = &self.observer {
            observer(match &answered {
                Ok(_) => QueryFact::Answered,
                Err(_) => QueryFact::Failed,
            });
        }
        Ok(json!({ "text": answered? }))
    }
}

impl QueryHost {
    /// The summary of `text` a read-only reader writes for `autoDelegateLargeReads`: one query
    /// on the session's model, with no tools, held to the session's spending caps like every
    /// query; a text past the query's context bound is read up to it.
    pub(crate) async fn summarize(&self, text: String) -> anyhow::Result<String> {
        let querier = self
            .querier
            .get()
            .ok_or_else(|| anyhow!("the reader is not available in this session yet"))?;
        let context: String = text.chars().take(CONTEXT_CHARS_MAX).collect();
        querier
            .query(&QueryRequest {
                prompt: SUMMARY_PROMPT.to_string(),
                context: Some(context),
                max_tokens: SUMMARY_MAX_TOKENS,
                model: None,
            })
            .await
    }
}

/// Register `rlm.query` over `host`.
pub(crate) fn register_query_handler(handlers: &mut HostRequestHandlers, host: &Arc<QueryHost>) {
    let host = Arc::clone(host);
    handlers.register(
        QUERY_REQUEST_TYPE,
        host_handler(move |payload| {
            let host = Arc::clone(&host);
            async move { host.answer(&payload.data).await }
        }),
    );
}

/// The session's [`ModelRoute`]: a `"provider/model"` selector the settings' `allowedModels`
/// admit (read from `cwd` and `agent_dir`), found among the signed-in models, its request auth
/// resolved through `session`'s credential pin, and sent behind `gate`.
pub(crate) fn model_route(
    gate: CostGate,
    agent_dir: PathBuf,
    cwd: PathBuf,
    session: Arc<tokio::sync::Mutex<SessionManager>>,
) -> ModelRoute {
    Arc::new(move |selector: String| {
        let (gate, agent_dir, cwd, session) = (
            gate.clone(),
            agent_dir.clone(),
            cwd.clone(),
            Arc::clone(&session),
        );
        Box::pin(async move {
            let pin = session
                .lock()
                .await
                .get_header()
                .and_then(pa_types::session::SessionHeader::credential_pin);
            let target = tokio::task::spawn_blocking(move || {
                crate::models::assert_model_allowed(
                    &crate::models::load_model_allowlist(&cwd, &agent_dir),
                    &selector,
                )?;
                let mut registry = crate::models::ModelRegistry::create(
                    crate::auth::AuthStorage::create(&agent_dir),
                    agent_dir.join("models.json"),
                );
                registry.set_credential_pin(&agent_dir, pin);
                let model = registry
                    .get_available()
                    .into_iter()
                    .find(|model| format!("{}/{}", model.provider, model.id) == selector)
                    .cloned()
                    .with_context(|| {
                        format!("no signed-in model is {selector}; (session-info \"models\") lists them")
                    })?;
                let resolved = registry.get_api_key_and_headers(&model, model.headers.as_ref());
                anyhow::ensure!(
                    resolved.ok,
                    "{}",
                    resolved
                        .error
                        .unwrap_or_else(|| format!("no request auth resolves for {selector}"))
                );
                Ok(ProviderTarget {
                    api_key: resolved.api_key,
                    model,
                    service_tier: None,
                    headers: resolved.headers,
                    admission_credential: resolved.admission_credential,
                })
            })
            .await
            .context("the request auth's thread panicked")??;
            let model = json_round_trip::<_, pa_agent::types::Model>(&target.model)
                .context("the model's wire shape did not convert")?;
            let stream = gate.wrap(switchable_stream_fn(Arc::new(std::sync::RwLock::new(
                Some(target),
            ))));
            Ok((model, stream))
        }) as futures::future::BoxFuture<'static, _>
    })
}

fn parse_request(data: &Value) -> anyhow::Result<QueryRequest> {
    let prompt = data
        .get("prompt")
        .and_then(Value::as_str)
        .filter(|prompt| !prompt.trim().is_empty())
        .context("rlm.query: the prompt must be a non-empty string")?;
    let count = prompt.chars().count();
    if count > PROMPT_CHARS_MAX {
        bail!(
            "rlm.query: the prompt is at most {PROMPT_CHARS_MAX} characters (got {count}); pass the text as context:"
        );
    }
    let context = match data.get("context") {
        None | Some(Value::Null) => None,
        Some(Value::String(context)) => {
            let count = context.chars().count();
            if count > CONTEXT_CHARS_MAX {
                bail!(
                    "rlm.query: context is at most {CONTEXT_CHARS_MAX} characters (got {count}); split it and query each part"
                );
            }
            Some(context.clone())
        }
        Some(other) => bail!("rlm.query: context must be a string, got {other}"),
    };
    let max_tokens = match data.get("maxTokens") {
        None | Some(Value::Null) => MAX_TOKENS_DEFAULT,
        Some(value) => value
            .as_u64()
            .filter(|tokens| (1..=MAX_TOKENS_MAX).contains(tokens))
            .with_context(|| {
                format!("rlm.query: max-tokens: is a whole number from 1 to {MAX_TOKENS_MAX}")
            })?,
    };
    let model = match data.get("model") {
        None | Some(Value::Null) => None,
        Some(Value::String(model)) if model.contains('/') && !model.trim().is_empty() => {
            Some(model.trim().to_string())
        }
        Some(other) => bail!(
            "rlm.query: model: is a \"provider/model\" selector as (session-info \"models\") lists them, got {other}"
        ),
    };
    Ok(QueryRequest {
        prompt: prompt.to_string(),
        context,
        max_tokens,
        model,
    })
}

#[cfg(test)]
mod tests;
