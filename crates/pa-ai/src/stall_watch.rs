//! Stream stall watch: a provider that keeps its connection open with keep-alive pings but sends
//! no content holds a turn for as long as the socket lives, since nothing on the stream ever
//! settles it. The watch times the gap between the events one stream emits, as the shared event
//! writer sees them; past [`STALL_TIMEOUT`] with none it cuts the stream: it cancels the provider
//! request through the stream's abort token and settles the stream as a `stream_drop` failure,
//! which the shared retry policy re-issues.
//!
//! Adapted from Nodecode's content clock (`src/engine/provider.lisp`, MIT), which cuts a stream
//! that pings without content. Pings and other frames that carry no content never reach the event
//! writer, so any event counts as progress here. The watch keeps no copy of the streamed reply
//! (one per event would copy the reply on every delta): the cut settles with the reply's identity
//! and no content, so the retry re-sends the request.

use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

use crate::event_stream::{AssistantMessageEventExt, Shared};
use crate::types::{AssistantMessage, AssistantMessageEvent, ErrorStopReason, Model, StopReason};
use crate::utils_inner::stream_failure::{
    record_stream_failure, stream_failure_message, ProviderError, StreamFailureError,
    StreamFailureInfo, StreamFailureKind,
};

/// How long a network provider's stream may go without an event before it is cut: the stream
/// idle timeout Codex CLI keeps (`stream_idle_timeout_ms`, 300 s). A long prefill or a thinking
/// phase that streams no deltas stays well inside it.
pub(crate) const STALL_TIMEOUT: Duration = Duration::from_secs(300);

/// A watch armed on one provider stream: the gap it allows, the request's abort token, the
/// identity the failure is recorded under, and when the stream last emitted an event.
pub(crate) struct StallWatch {
    timeout: Duration,
    cancel: CancellationToken,
    provider: String,
    model: String,
    api: String,
    progress: Mutex<Progress>,
}

/// When the stream last emitted an event, and the identity of the reply it is streaming (its
/// first event's partial message without content).
struct Progress {
    last_event: Instant,
    reply: Option<AssistantMessage>,
}

impl StallWatch {
    pub(crate) fn new(timeout: Duration, cancel: CancellationToken, model: &Model) -> Self {
        Self {
            timeout,
            cancel,
            provider: model.provider.clone(),
            model: model.id.clone(),
            api: model.api.clone(),
            progress: Mutex::new(Progress {
                last_event: Instant::now(),
                reply: None,
            }),
        }
    }

    /// Record that the stream emitted `event`.
    pub(crate) fn observe(&self, event: &AssistantMessageEvent) {
        let mut progress = self
            .progress
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        progress.last_event = Instant::now();
        if progress.reply.is_none() {
            let mut reply = event.partial().clone();
            reply.content.clear();
            progress.reply = Some(reply);
        }
    }

    /// The terminal `stream_drop` error that settles a stalled stream, built from the reply's
    /// identity (or `fallback`'s, when the stream emitted nothing).
    fn stalled(&self, fallback: AssistantMessage) -> AssistantMessageEvent {
        let mut message = self
            .progress
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .reply
            .clone()
            .unwrap_or(fallback);
        message.content.clear();
        message.stop_reason = StopReason::Error;
        let info = StreamFailureInfo {
            kind: StreamFailureKind::StreamDrop,
            provider_error_type: Some("stream_drop".to_string()),
            ..StreamFailureInfo::unknown()
        };
        let detail = format!(
            "the stream sent nothing for {} s and was cut",
            self.timeout.as_secs()
        );
        let failure = StreamFailureError {
            message: stream_failure_message(&info, Some(&detail)),
            info,
        };
        message.error_message = Some(failure.message.clone());
        record_stream_failure(
            (&self.provider, &self.model, &self.api),
            &mut message,
            &ProviderError::StreamFailure(failure),
        );
        AssistantMessageEvent::Error {
            reason: ErrorStopReason::Error,
            error: message,
        }
    }
}

/// Run `watch` over the stream `shared` until the stream ends or stalls. Holds the stream only
/// weakly, so a stream dropped by its reader ends the watch at its next check.
pub(crate) async fn run(watch: Arc<StallWatch>, shared: Weak<Shared>, fallback: AssistantMessage) {
    loop {
        let deadline = {
            let progress = watch
                .progress
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            progress.last_event + watch.timeout
        };
        tokio::time::sleep_until(deadline).await;
        let Some(shared) = shared.upgrade() else {
            return;
        };
        if shared.is_done() {
            return;
        }
        let last_event = watch
            .progress
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .last_event;
        if Instant::now() >= last_event + watch.timeout {
            watch.cancel.cancel();
            shared.push(watch.stalled(fallback));
            return;
        }
    }
}

#[cfg(test)]
mod tests;
