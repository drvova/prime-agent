//! The launch prepaint: the tray values the last attach confirmed, drawn in the first frame before
//! the daemon answers and dropped by the attach that replaces them.

use super::{ChromeState, ContextReading, ContextUsage};
use crate::client_settings::PrepaintChrome;

impl ChromeState {
    /// Draw `cached` (the last attach's tray values) until this run's attach lands: the tray
    /// shows them dimmed ([`ChromeState::predicted`]), and a context reading as stale (`~`).
    pub(crate) fn prepaint(&mut self, cached: &PrepaintChrome) {
        self.model_id.clone_from(&cached.model_id);
        self.model_provider.clone_from(&cached.model_provider);
        self.thinking_suffix.clone_from(&cached.thinking_suffix);
        self.service_tier.clone_from(&cached.service_tier);
        self.context = cached
            .context_window
            .filter(|window| *window > 0)
            .map(|context_window| ContextUsage {
                tokens: cached.context_tokens.unwrap_or_default(),
                context_window,
                reading: ContextReading::Stale,
                last_request: None,
            });
        self.predicted = true;
    }

    /// Drop the prepainted values before an attach folds its own: a value the attach does not
    /// report must not survive as if it had.
    pub(crate) fn drop_prediction(&mut self) {
        if std::mem::take(&mut self.predicted) {
            self.model_id = None;
            self.model_provider = None;
        }
    }

    /// The tray values an attach confirmed, as the next launch's prepaint records them.
    pub(crate) fn prepaint_record(&self) -> PrepaintChrome {
        let context = self
            .context
            .filter(|context| context.reading != ContextReading::Unknown);
        PrepaintChrome {
            model_id: self.model_id.clone(),
            model_provider: self.model_provider.clone(),
            thinking_suffix: self.thinking_suffix.clone(),
            service_tier: self.service_tier.clone(),
            context_tokens: context.map(|context| context.tokens),
            context_window: self.context.map(|context| context.context_window),
        }
    }
}
