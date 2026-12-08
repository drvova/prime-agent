//! Provider-native compaction: a provider's own summary of a conversation prefix, which a
//! compaction stores beside its readable summary and replays as the head of later requests to the
//! model that wrote it ([`NativeCompaction`]).
//!
//! The session engine asks only the provider-neutral questions here: whether a model's provider
//! serves it ([`support`]) and, when it does, to run it ([`compact`]). Each provider owns its wire
//! format: the request, the outcomes its documentation names, and how its stream replays the
//! payload in place of the summary text. A provider that serves none answers `None` and the
//! compaction writes its own summary.

use std::future::Future;
use std::pin::Pin;

use crate::types::{Context, Message, Model, SimpleStreamOptions, Usage};
pub use pa_types::ai::{NativeCompaction, NativeCompactionFormat};

/// Whether the provider's compaction is readable text.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NativeSummary {
    /// The result carries the summary as text: it stands as the compaction's readable summary.
    Readable,
    /// The result is opaque to the client: the compaction writes a readable summary of its own
    /// beside it, for every reader and model that cannot replay the payload.
    Opaque,
}

/// What a provider's native compaction gives for a model.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct NativeCompactionSupport {
    pub format: NativeCompactionFormat,
    pub summary: NativeSummary,
}

/// One native compaction request: the context's messages are what the compaction replaces (an
/// earlier native compaction first, replayed as such), its system prompt and tools the session's.
pub struct NativeCompactionRequest {
    /// The summary instructions, for a provider whose compaction takes them; a provider drops
    /// what its limits refuse.
    pub instructions: Option<String>,
    /// Credentials, headers, session id, cancellation, output budget and reasoning, as a summary
    /// call's.
    pub options: SimpleStreamOptions,
}

/// A native compaction the provider wrote.
#[derive(Debug, Clone, PartialEq)]
pub struct NativeCompactionOutput {
    /// The payload to store, its `companion` empty (the caller adds its own).
    pub compaction: NativeCompaction,
    /// The readable summary, for a [`NativeSummary::Readable`] format.
    pub summary: Option<String>,
    /// What the compaction billed, priced on the model.
    pub usage: Usage,
}

/// A native compaction that wrote nothing usable: the caller writes its own summary.
#[derive(Debug, Clone, PartialEq)]
pub struct NativeCompactionFailure {
    pub message: String,
    /// What the attempts billed before they failed, when any reached the provider.
    pub usage: Option<Usage>,
}

impl NativeCompactionFailure {
    #[must_use]
    pub fn new(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
            usage: None,
        }
    }
}

impl std::fmt::Display for NativeCompactionFailure {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.message)
    }
}

impl std::error::Error for NativeCompactionFailure {}

/// The future a provider's [`crate::Provider::compact`] returns: boxed, since providers are
/// held as trait objects.
pub type NativeCompactionFuture =
    Pin<Box<dyn Future<Output = Result<NativeCompactionOutput, NativeCompactionFailure>> + Send>>;

/// The native compaction `model`'s provider serves for it, if any.
#[must_use]
pub fn support(model: &Model) -> Option<NativeCompactionSupport> {
    crate::registry::ensure_builtins();
    crate::registry::get_api_provider(&model.api)?.native_compaction(model)
}

/// Run `model`'s provider's own compaction of `context`'s messages.
///
/// # Errors
///
/// Returns the failure when the provider serves no native compaction for the model, the request
/// fails, or the reply carries no compaction; the caller writes its own summary.
pub async fn compact(
    model: &Model,
    context: &Context,
    request: NativeCompactionRequest,
) -> Result<NativeCompactionOutput, NativeCompactionFailure> {
    crate::registry::ensure_builtins();
    let Some(provider) = crate::registry::get_api_provider(&model.api) else {
        return Err(NativeCompactionFailure::new(format!(
            "No API provider registered for api: {}",
            model.api
        )));
    };
    if provider.native_compaction(model).is_none() {
        return Err(NativeCompactionFailure::new(format!(
            "{} serves no native compaction for {}",
            model.provider, model.id
        )));
    }
    let model = crate::stream::resolve_base_url(model).map_err(NativeCompactionFailure::new)?;
    provider.compact(model.as_ref(), context, request).await
}

/// The native compaction a request's first message replays to `model`: the compaction summary
/// message's payload, when `model` is the model that wrote it and its provider (`supported`)
/// still serves that format. Any other request sends the message's readable text.
pub(crate) fn replayed(
    model: &Model,
    context: &Context,
    supported: Option<NativeCompactionSupport>,
) -> Option<NativeCompaction> {
    let supported = supported?;
    let Some(Message::User(first)) = context.messages.first() else {
        return None;
    };
    let native = first.native_compaction()?;
    (native.format == supported.format
        && native.provider == model.provider
        && native.api == model.api
        && native.model == model.id)
        .then_some(native)
}

#[cfg(test)]
pub(crate) mod test_server;
