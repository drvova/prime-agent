//! `image.describe`: one standalone request that shows images to a model that can see them and
//! returns its text, for `(attach-image path #:ask question)` and for `attach-image` on a session
//! whose model takes no images (the image is described as text instead of attached).
//!
//! The request is the images, already fitted by the kernel, and the question (or, without one, a
//! fixed instruction to describe them faithfully); no tools and no conversation, so it neither
//! grows the transcript nor touches the main loop's cached prefix. The kernel names who looks:
//! the session's own model (its provider stream, as `rlm.decide` asks), or the `imageModel`
//! setting's model, resolved and authenticated as the image-turn route resolves it. Each call is
//! billed to the session as a `model_usage` row (source `image`).

use std::fmt::Write as _;
use std::path::PathBuf;
use std::sync::{Arc, OnceLock, Weak};
use std::time::Duration;

use anyhow::{anyhow, bail, Context as _};
use pa_agent::agent::Agent;
use pa_agent::stream::{LlmContext, StreamFn, StreamRequestOptions};
use pa_agent::types::{
    AssistantContent, ImageContent, Message, StopReason, TextContent, ThinkingLevel, UserContent,
    UserMessage, UserPart,
};
use serde_json::{json, Value};

use super::model_usage::ModelUsage;
use super::provider_adapter::{stream_once, ProviderTarget};
use super::rlm_usage::RlmChildUsageStore;
use crate::kernel::shared::{host_handler, HostRequestHandlers};

/// The host request the kernel's `attach-image` sends to ask about or describe images.
pub(crate) const IMAGE_DESCRIBE_REQUEST_TYPE: &str = "image.describe";
/// Output cap of one answer: room for a long description and a thinking model's reasoning.
const MAX_OUTPUT_TOKENS: u64 = 4096;
/// Wall-clock cap of one answer; past it the cell gets the timeout as its error.
const TIMEOUT: Duration = Duration::from_secs(120);
/// The `model_usage` source of an answer.
const USAGE_SOURCE: &str = "image";
const QUESTION_CHARS_MAX: usize = 4_000;

const INSTRUCTION: &str = "You look at images for an agent that cannot see them. Answer only \
from what the images show; say when something is unreadable or not shown rather than guessing.";

/// What the model is asked when the kernel describes images for a text-only session.
const DESCRIBE_PROMPT: &str = "Describe each image faithfully for a reader who cannot see it, \
one after another, each headed by its number. Transcribe all visible text verbatim, keeping its \
reading order. Describe the layout (what is where, in which region), the elements and their \
state (controls, panels, charts with their axes and values, diagrams with their connections), \
colors where they carry meaning, and any notable details, errors or highlights. Do not \
interpret beyond what is shown.";

/// The model that looks at the images.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Viewer {
    /// The session's own model, which takes images.
    Session,
    /// The `imageModel` setting's model.
    ImageModel,
}

/// One parsed `image.describe` request.
#[derive(Debug, Clone, PartialEq)]
struct DescribeRequest {
    images: Vec<ImageContent>,
    /// `None`: describe the images.
    question: Option<String>,
    viewer: Viewer,
}

fn parse_request(data: &Value) -> anyhow::Result<DescribeRequest> {
    let images: Vec<ImageContent> = data
        .get("images")
        .cloned()
        .map(serde_json::from_value)
        .transpose()
        .context("image.describe: images must be a list of {mimeType, data}")?
        .unwrap_or_default();
    if images.is_empty() {
        bail!("image.describe: pass at least one image");
    }
    let question = match data.get("question") {
        None | Some(Value::Null) => None,
        Some(Value::String(question)) if question.trim().is_empty() => {
            bail!("attach-image: #:ask takes a non-empty question")
        }
        Some(Value::String(question)) => {
            let count = question.chars().count();
            if count > QUESTION_CHARS_MAX {
                bail!(
                    "attach-image: the #:ask question is at most {QUESTION_CHARS_MAX} characters (got {count})"
                );
            }
            Some(question.clone())
        }
        Some(other) => bail!("attach-image: #:ask takes a question string, not {other}"),
    };
    let viewer = match data.get("viewer").and_then(Value::as_str) {
        Some("session") => Viewer::Session,
        Some("imageModel") => Viewer::ImageModel,
        other => bail!("image.describe: viewer must be session or imageModel, not {other:?}"),
    };
    Ok(DescribeRequest {
        images,
        question,
        viewer,
    })
}

/// The `imageModel` setting's model as a provider target: listed, image-capable and
/// authenticated, as the image-turn route requires.
fn image_model_target(
    cwd: &std::path::Path,
    agent_dir: &std::path::Path,
) -> anyhow::Result<ProviderTarget> {
    let settings = crate::settings::SettingsManager::create(cwd, agent_dir);
    let Some(reference) = settings.get_image_model() else {
        bail!(
            "attach-image: the session's model does not take images and no imageModel is set to look \
             at them. Set \"imageModel\" in settings.json to an image-capable model (\"provider/model-id\", \
             e.g. \"anthropic/claude-sonnet-4-5\"), spawn a child on a model whose (session-info \
             \"models\") row has image_input #t and ask it to attach the file, or tell the user to \
             switch to a model that takes images."
        );
    };
    let unusable = || {
        anyhow!(
            "attach-image: imageModel \"{reference}\" is not an available, image-capable, \
             authenticated model; fix the imageModel setting (settings.json) or sign in to its provider"
        )
    };
    let auth = crate::auth::AuthStorage::create(agent_dir);
    let mut registry = crate::models::ModelRegistry::create(auth, agent_dir.join("models.json"));
    let available: Vec<pa_types::ai::Model> =
        registry.get_available().into_iter().cloned().collect();
    let model = crate::models::find_exact_model_reference_match(&reference, &available)
        .filter(|model| model.input.contains(&pa_types::ai::ModelInput::Image))
        .cloned()
        .ok_or_else(unusable)?;
    let resolved = registry.get_api_key_and_headers(&model, model.headers.as_ref());
    if !resolved.ok {
        return Err(unusable());
    }
    Ok(ProviderTarget {
        api_key: resolved.api_key,
        model: resolved.request_model.unwrap_or(model),
        service_tier: None,
        headers: resolved.headers,
        admission_credential: resolved.admission_credential,
    })
}

/// The session's image asker: its agent (weakly, as the decider holds it: the kernel's handlers
/// reach it, and a strong edge would keep a dropped session alive), its provider function, where
/// the settings are read, and where the call's usage is billed.
pub(crate) struct ImageAsker {
    agent: Weak<Agent>,
    stream_fn: StreamFn,
    usage_store: Arc<dyn RlmChildUsageStore>,
    cwd: PathBuf,
    agent_dir: PathBuf,
}

impl ImageAsker {
    #[must_use]
    pub(crate) fn new(
        agent: Weak<Agent>,
        stream_fn: StreamFn,
        usage_store: Arc<dyn RlmChildUsageStore>,
        cwd: PathBuf,
        agent_dir: PathBuf,
    ) -> Self {
        Self {
            agent,
            stream_fn,
            usage_store,
            cwd,
            agent_dir,
        }
    }

    /// One capped provider call that shows the images and returns `{text, model}`; its usage
    /// is billed to the session whatever the answer.
    #[tracing::instrument(name = "image_describe", skip_all)]
    async fn answer(&self, request: DescribeRequest) -> anyhow::Result<Value> {
        let agent = self
            .agent
            .upgrade()
            .ok_or_else(|| anyhow!("attach-image: the session is closed"))?;
        let state = agent.state().await;
        let count = request.images.len();
        let mut prompt = match &request.question {
            Some(question) => question.trim().to_string(),
            None => DESCRIBE_PROMPT.to_string(),
        };
        if count > 1 {
            let _ = write!(prompt, "\n\n({count} images, in order.)");
        }
        let mut parts: Vec<UserPart> = request.images.into_iter().map(UserPart::Image).collect();
        parts.push(UserPart::Text(TextContent {
            text: prompt,
            text_signature: None,
        }));
        let context = LlmContext {
            system_prompt: Some(INSTRUCTION.to_string()),
            messages: vec![Message::User(UserMessage {
                content: UserContent::Parts(parts),
                timestamp: pa_agent::now_ms(),
            })],
            tools: Vec::new(),
        };
        // Minimal effort, as a decision asks: at the session's own a reasoning model can spend
        // the cap thinking; off only when the session's is off.
        let reasoning = match state.thinking_level {
            ThinkingLevel::Off => ThinkingLevel::Off,
            ThinkingLevel::Minimal
            | ThinkingLevel::Low
            | ThinkingLevel::Medium
            | ThinkingLevel::High
            | ThinkingLevel::Xhigh
            | ThinkingLevel::Max => ThinkingLevel::Minimal,
        };
        let options = StreamRequestOptions {
            max_tokens: Some(MAX_OUTPUT_TOKENS),
            reasoning,
            session_id: agent.session_id().map(str::to_string),
            // Never the session's Codex socket or its continuation.
            transport: Some(pa_agent::types::Transport::Sse),
            ..StreamRequestOptions::default()
        };
        let call = async {
            let mut stream = match request.viewer {
                Viewer::Session => (self.stream_fn)(state.model, context, options).await?,
                Viewer::ImageModel => {
                    let (cwd, agent_dir) = (self.cwd.clone(), self.agent_dir.clone());
                    // The settings and auth reads are blocking I/O.
                    let target =
                        tokio::task::spawn_blocking(move || image_model_target(&cwd, &agent_dir))
                            .await??;
                    stream_once(target, context, options)?
                }
            };
            while stream.next_event().await.is_some() {}
            stream.result().await
        };
        let reply = tokio::time::timeout(TIMEOUT, call).await.map_err(|_| {
            anyhow!("attach-image: the image model did not answer within {TIMEOUT:?}")
        })??;
        let usage = serde_json::to_value(&reply.usage)
            .and_then(serde_json::from_value::<pa_types::ai::Usage>)
            .ok()
            .and_then(|usage| ModelUsage::new(USAGE_SOURCE, &reply.provider, &reply.model, usage));
        if let Some(usage) = usage {
            let session_id = agent.session_id().unwrap_or_default().to_string();
            if let Err(error) = self.usage_store.append_model_usage(session_id, usage).await {
                tracing::warn!("image.describe usage row not persisted: {error}");
            }
        }
        if reply.stop_reason == StopReason::Error {
            bail!("attach-image: {}", reply.error_message.unwrap_or_default());
        }
        let text: String = reply
            .content
            .iter()
            .filter_map(|block| match block {
                AssistantContent::Text(text) => Some(text.text.as_str()),
                AssistantContent::Thinking(_) | AssistantContent::ToolCall(_) => None,
            })
            .collect();
        if text.trim().is_empty() {
            bail!(
                "attach-image: {}/{} answered with no text",
                reply.provider,
                reply.model
            );
        }
        Ok(json!({
            "text": text.trim(),
            "model": format!("{}/{}", reply.provider, reply.model),
        }))
    }
}

/// The `image.describe` host side of one session: the late-bound asker (the handler registers
/// before the agent exists).
#[derive(Default)]
pub(crate) struct ImageAskHost {
    asker: OnceLock<ImageAsker>,
}

impl ImageAskHost {
    /// Bind the session's asker (the engine, once its agent exists). A second bind is ignored.
    pub(crate) fn bind(&self, asker: ImageAsker) {
        let _ = self.asker.set(asker);
    }
}

/// Register `image.describe` over `host`.
pub(crate) fn register_image_ask_handler(
    handlers: &mut HostRequestHandlers,
    host: &Arc<ImageAskHost>,
) {
    let host = Arc::clone(host);
    handlers.register(
        IMAGE_DESCRIBE_REQUEST_TYPE,
        host_handler(move |payload| {
            let host = Arc::clone(&host);
            async move {
                let request = parse_request(&payload.data)?;
                let asker = host.asker.get().ok_or_else(|| {
                    anyhow!("attach-image cannot ask about images in this session yet")
                })?;
                asker.answer(request).await
            }
        }),
    );
}

#[cfg(test)]
mod tests;
