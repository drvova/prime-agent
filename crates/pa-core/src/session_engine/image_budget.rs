//! The request's image budget: a long session collects screenshots and attached images, and a
//! provider takes only so many in one request (`pa_ai::image_limits`). The request view keeps the
//! newest images a request to the model can carry and stands a one-line placeholder in for each
//! older one, and for one larger than the provider's per-image limit. The `images.maxInContext`
//! setting lowers the count further. Like the context edits beside it, this changes the request
//! view only: the stored transcript and what clients show keep every image.
//!
//! Prompt cache: the view is a function of the history, and the oldest images go in steps of a
//! tenth of the limit, so the cache breaks at the oldest kept image once per step's worth of new
//! images rather than on every one. Each placeholder's text depends only on the model's limit.
//!
//! The context estimate behind the compaction threshold sizes the images the same plan keeps by
//! the provider's formula (`pa_ai::image_limits::image_tokens`), and an evicted one as its
//! placeholder.

use std::io::Cursor;
use std::sync::{Arc, OnceLock, Weak};

use base64::Engine as _;
use pa_agent::agent::Agent;
use pa_agent::agent_loop::TransformContextFn;
use pa_agent::types::{
    AgentMessage, Message, TextContent, ToolResultContent, UserContent, UserPart,
};
use pa_ai::image_limits::{image_limits, image_tokens, ImageLimits, UNSIZED_IMAGE_TOKENS};
use pa_types::ai::{ImageContent, Model, UserContent as SessionContent, UserContentBlock};
use pa_types::session::AgentMessage as SessionMessage;

use super::compaction::ImageCosting;

/// What one request does with one image.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ImageFate {
    /// The request carries it.
    Sent,
    /// Past the request's image count or byte budget, oldest first.
    Older,
    /// Larger than the provider takes.
    TooLarge,
}

/// The images a request to one model carries: the provider's limits, the count lowered by the
/// `images.maxInContext` setting.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct ImageBudget {
    limits: ImageLimits,
}

impl ImageBudget {
    fn new(api: &str, max_in_context: Option<u64>) -> Self {
        let mut limits = image_limits(api);
        if let Some(cap) = max_in_context {
            limits.max_images = limits
                .max_images
                .min(usize::try_from(cap).unwrap_or(usize::MAX));
        }
        Self { limits }
    }

    /// The fate of each image, oldest first, by the length of its base64 data.
    fn plan(&self, sizes: &[usize]) -> Vec<ImageFate> {
        let limits = self.limits;
        let mut fates: Vec<ImageFate> = sizes
            .iter()
            .map(|&size| {
                if size > limits.max_image_bytes {
                    ImageFate::TooLarge
                } else {
                    ImageFate::Sent
                }
            })
            .collect();
        let fitting = fates
            .iter()
            .filter(|fate| **fate == ImageFate::Sent)
            .count();
        let step = (limits.max_images / 10).max(1);
        let mut evict = fitting
            .saturating_sub(limits.max_images)
            .div_ceil(step)
            .saturating_mul(step);
        for fate in &mut fates {
            if evict == 0 {
                break;
            }
            if *fate == ImageFate::Sent {
                *fate = ImageFate::Older;
                evict -= 1;
            }
        }
        let mut carried = 0usize;
        for (fate, size) in fates.iter_mut().zip(sizes).rev() {
            if *fate == ImageFate::Sent {
                carried = carried.saturating_add(*size);
                if carried > limits.max_request_image_bytes {
                    *fate = ImageFate::Older;
                }
            }
        }
        fates
    }

    /// The text that stands in for an image the request does not send.
    fn placeholder(&self, fate: ImageFate) -> Option<String> {
        let max_images = self.limits.max_images;
        match fate {
            ImageFate::Sent => None,
            ImageFate::Older => Some(format!(
                "[image omitted from this request: among the oldest past this model's budget of {max_images} images; it is still in the transcript]"
            )),
            ImageFate::TooLarge => Some(
                "[image omitted from this request: larger than this model takes; it is still in the transcript]"
                    .to_string(),
            ),
        }
    }
}

/// Visit each image block of the loop's `messages` in order, by its base64 data; one `replace`
/// answers with text becomes that text.
fn replace_images(messages: &mut [AgentMessage], mut replace: impl FnMut(&str) -> Option<String>) {
    for message in messages {
        match message {
            AgentMessage::Standard(Message::User(user)) => match &mut user.content {
                UserContent::Parts(parts) => {
                    for part in parts {
                        if let UserPart::Image(image) = part {
                            if let Some(text) = replace(&image.data) {
                                *part = UserPart::Text(TextContent {
                                    text,
                                    text_signature: None,
                                });
                            }
                        }
                    }
                }
                UserContent::Text(_) => {}
            },
            AgentMessage::Standard(Message::ToolResult(result)) => {
                for block in &mut result.content {
                    if let ToolResultContent::Image(image) = block {
                        if let Some(text) = replace(&image.data) {
                            *block = ToolResultContent::text(text);
                        }
                    }
                }
            }
            AgentMessage::Standard(Message::Assistant(_)) | AgentMessage::Custom(_) => {}
        }
    }
}

/// What the request view reads of the model a request goes to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct RequestModel {
    /// Its API, which decides its image limits.
    pub(crate) api: String,
    /// Its context window (0 when unknown).
    pub(crate) context_window: u64,
}

/// Reads the model the next request goes to.
pub(crate) type ModelProbe = Arc<dyn Fn() -> pa_agent::BoxFut<'static, RequestModel> + Send + Sync>;

/// The model a request goes to: a run's routed override, else the session model, else (before
/// the agent binds) `fallback`. In-memory reads only.
pub(crate) fn model_probe(slot: Arc<OnceLock<Weak<Agent>>>, fallback: RequestModel) -> ModelProbe {
    Arc::new(move || {
        let slot = Arc::clone(&slot);
        let fallback = fallback.clone();
        Box::pin(async move {
            let Some(agent) = slot.get().and_then(Weak::upgrade) else {
                return fallback;
            };
            let model = match agent.model_override() {
                Some(routed) => routed.model,
                None => agent.state().await.model,
            };
            RequestModel {
                api: model.api,
                context_window: model.context_window,
            }
        })
    })
}

/// Observes the images each request evicted (adoption telemetry; counts only).
pub(crate) type EvictionObserver = Arc<dyn Fn(u64) + Send + Sync>;

/// The request-view transform that runs `inner` and then keeps the images the request to the
/// probed model carries, at most `max_in_context` of them (`images.maxInContext`).
pub(crate) fn view(
    inner: TransformContextFn,
    model: ModelProbe,
    max_in_context: Option<u64>,
    observer: Option<EvictionObserver>,
) -> TransformContextFn {
    Arc::new(move |messages, signal| {
        let viewed = inner(messages, signal);
        let model = Arc::clone(&model);
        let observer = observer.clone();
        Box::pin(async move {
            let mut messages = viewed.await?;
            let budget = ImageBudget::new(&model().await.api, max_in_context);
            let mut sizes = Vec::new();
            replace_images(&mut messages, |data| {
                sizes.push(data.len());
                None
            });
            let mut fates = budget.plan(&sizes).into_iter();
            let mut evicted = 0u64;
            replace_images(&mut messages, |_| {
                let placeholder = budget.placeholder(fates.next().unwrap_or(ImageFate::Sent));
                evicted += u64::from(placeholder.is_some());
                placeholder
            });
            if evicted > 0 {
                if let Some(observer) = observer {
                    observer(evicted);
                }
            }
            Ok(messages)
        })
    })
}

/// The flat size of an image when no model is known (about a 1,000 x 900 Claude image).
const FLAT_IMAGE_TOKENS: u64 = 1_200;

/// The tokens each image of a context costs, in order: the context estimate's image sizes.
pub(crate) struct ContextImages<'a> {
    /// The model the request goes to and its image budget; `None` sizes every image flat.
    request: Option<(&'a Model, ImageBudget)>,
    /// What the request does with each image, oldest first.
    fates: Vec<ImageFate>,
    /// The index of the next image [`ContextImages::tokens`] sizes.
    next: usize,
}

impl<'a> ContextImages<'a> {
    /// Plan the images of `messages` under `costing`.
    pub(crate) fn new(costing: ImageCosting<'a>, messages: &[SessionMessage]) -> Self {
        let request = match costing {
            ImageCosting::Flat => None,
            ImageCosting::Request {
                model,
                max_in_context,
            } => Some((model, ImageBudget::new(&model.api, max_in_context))),
        };
        let fates = request.map_or_else(Vec::new, |(_, budget)| {
            let sizes: Vec<usize> = messages
                .iter()
                .flat_map(session_images)
                .map(|image| image.data.len())
                .collect();
            budget.plan(&sizes)
        });
        Self {
            request,
            fates,
            next: 0,
        }
    }

    /// Pass over the images of `messages` without sizing them.
    pub(crate) fn skip(&mut self, messages: &[SessionMessage]) {
        self.next += messages.iter().flat_map(session_images).count();
    }

    /// The tokens of the next image, `image`: by the provider's formula when the request sends
    /// it (its pixel size read from its header), its placeholder's when the request evicts it.
    pub(crate) fn tokens(&mut self, image: &ImageContent) -> u64 {
        let fate = self
            .fates
            .get(self.next)
            .copied()
            .unwrap_or(ImageFate::Sent);
        self.next += 1;
        let Some((model, budget)) = self.request else {
            return FLAT_IMAGE_TOKENS;
        };
        match budget.placeholder(fate) {
            Some(text) => (text.chars().count() as u64).div_ceil(4),
            // The pixel size from its header; an image that does not decode is unsized.
            None => base64::engine::general_purpose::STANDARD
                .decode(image.data.trim())
                .ok()
                .and_then(|bytes| {
                    image::ImageReader::new(Cursor::new(bytes))
                        .with_guessed_format()
                        .ok()
                })
                .and_then(|reader| reader.into_dimensions().ok())
                .map_or(UNSIZED_IMAGE_TOKENS, |(width, height)| {
                    image_tokens(&model.api, width, height)
                }),
        }
    }
}

/// The image blocks of one session message, in order.
fn session_images(message: &SessionMessage) -> impl Iterator<Item = &ImageContent> {
    let blocks: &[UserContentBlock] = match message {
        SessionMessage::User(user) => match &user.content {
            SessionContent::Blocks(blocks) => blocks,
            SessionContent::Text(_) => &[],
        },
        SessionMessage::Custom(custom) => match &custom.content {
            SessionContent::Blocks(blocks) => blocks,
            SessionContent::Text(_) => &[],
        },
        SessionMessage::ToolResult(result) => &result.content,
        SessionMessage::Assistant(_)
        | SessionMessage::BashExecution(_)
        | SessionMessage::BranchSummary(_)
        | SessionMessage::CompactionSummary(_) => &[],
    };
    blocks.iter().filter_map(|block| match block {
        UserContentBlock::Image(image) => Some(image),
        UserContentBlock::Text(_) | UserContentBlock::Raw(_) => None,
    })
}

#[cfg(test)]
mod tests;
