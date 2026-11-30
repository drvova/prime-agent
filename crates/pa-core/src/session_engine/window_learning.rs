//! The session's side of learned context windows (`models::learned_window`): every provider
//! request passes through [`learn_windows`], which
//!
//! - before the request, lowers the session model's window to its learned ceiling when the model
//!   states no window or a larger one, so the session's compaction decisions after it use the
//!   window the provider actually holds (every way a model is set, a switch included, is
//!   corrected at its first request);
//! - after a request the provider rejected as too long, records the request's estimated size as
//!   the model's ceiling and lowers the session model's window to it;
//! - after a request that succeeded with more input tokens than the ceiling, drops the ceiling
//!   (the session keeps the lower window until its model is set again).
//!
//! The estimate is the compaction estimator's chars/4 over the request's system prompt, messages
//! and tool definitions, the same estimate compaction compares against the window.

use std::sync::{Arc, OnceLock, Weak};

use pa_agent::agent::Agent;
use pa_agent::stream::{AssistantMessageEvent, LlmContext, ModelStream, StreamFn};
use pa_agent::types::{AssistantMessage, Model, StopReason};

use crate::models::learned_window::LearnedWindows;

/// Wrap `stream_fn` so the session learns and applies context windows from its requests; the
/// session's agent binds into `agent` once it exists (weakly, so the seam pins nothing).
pub(crate) fn learn_windows(
    stream_fn: StreamFn,
    windows: Arc<LearnedWindows>,
    agent: Arc<OnceLock<Weak<Agent>>>,
) -> StreamFn {
    Arc::new(move |model, context, options| {
        let windows = Arc::clone(&windows);
        let agent = Arc::clone(&agent);
        let estimated_tokens = estimate_tokens(&context);
        let started = stream_fn(model.clone(), context, options);
        Box::pin(async move {
            if let Some(window) =
                windows.corrected_window(&model.provider, &model.id, model.context_window)
            {
                lower_window(&agent, &model, window).await;
            }
            let inner = started.await?;
            let watched: Box<dyn ModelStream> = Box::new(WindowWatch {
                inner,
                windows,
                agent,
                model,
                estimated_tokens,
                settled: false,
            });
            Ok(watched)
        })
    })
}

/// Lower the session model's window to `window` while the session still runs `model`.
async fn lower_window(agent: &OnceLock<Weak<Agent>>, model: &Model, window: u64) {
    let Some(agent) = agent.get().and_then(Weak::upgrade) else {
        return;
    };
    agent
        .update_model(|current| {
            let same = current.provider == model.provider && current.id == model.id;
            if same && (current.context_window == 0 || window < current.context_window) {
                current.context_window = window;
            }
        })
        .await;
}

/// The compaction estimator's size of a request (chars/4 over its prompt, messages and tools).
fn estimate_tokens(context: &LlmContext) -> u64 {
    let chars = context.system_prompt.as_deref().map_or(0, str::len)
        + serde_json::to_string(&context.messages).map_or(0, |text| text.len())
        + serde_json::to_string(&context.tools).map_or(0, |text| text.len());
    (chars as u64).div_ceil(4)
}

/// A provider stream whose settled reply teaches the model's window.
struct WindowWatch {
    inner: Box<dyn ModelStream>,
    windows: Arc<LearnedWindows>,
    agent: Arc<OnceLock<Weak<Agent>>>,
    model: Model,
    estimated_tokens: u64,
    settled: bool,
}

impl WindowWatch {
    async fn settle(&mut self, reply: &AssistantMessage) {
        if std::mem::replace(&mut self.settled, true) {
            return;
        }
        let (provider, id) = (&self.model.provider, &self.model.id);
        match reply.stop_reason {
            StopReason::Error => {
                if super::provider_retry::is_context_overflow_failure(
                    reply,
                    self.model.context_window,
                ) {
                    if let Some(ceiling) =
                        self.windows
                            .record_overflow(provider, id, self.estimated_tokens)
                    {
                        lower_window(&self.agent, &self.model, ceiling).await;
                    }
                }
            }
            StopReason::Aborted => {}
            StopReason::Stop | StopReason::Length | StopReason::ToolUse => {
                let usage = &reply.usage;
                self.windows.record_success(
                    provider,
                    id,
                    usage.input + usage.cache_read + usage.cache_write,
                );
            }
        }
    }
}

impl ModelStream for WindowWatch {
    fn next_event(&mut self) -> pa_agent::BoxFut<'_, Option<AssistantMessageEvent>> {
        Box::pin(async move {
            let event = self.inner.next_event().await;
            match &event {
                Some(AssistantMessageEvent::Done { message, .. }) => self.settle(message).await,
                Some(AssistantMessageEvent::Error { error, .. }) => self.settle(error).await,
                _ => {}
            }
            event
        })
    }

    fn result(&mut self) -> pa_agent::BoxFut<'_, anyhow::Result<AssistantMessage>> {
        Box::pin(async move {
            let result = self.inner.result().await;
            if let Ok(reply) = &result {
                self.settle(reply).await;
            }
            result
        })
    }

    fn close(&mut self) {
        self.inner.close();
    }
}

#[cfg(test)]
mod tests;
