//! A provider's own compaction of the conversation (provider-native compaction): the opaque
//! payload a compaction row keeps beside its readable summary, and how it rides the compaction
//! summary's user message to the provider that can replay it.
use super::{Deserialize, Serialize, UserMessage, Value};

/// The key of the compaction summary message's [`NativeCompaction`] on the converted
/// [`UserMessage`] (its flattened `rest` map). The message's text stays the readable summary,
/// so a provider that cannot replay the payload sends the text as before.
pub const NATIVE_COMPACTION_KEY: &str = "nativeCompaction";

/// Which provider wire format a [`NativeCompaction`] payload is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum NativeCompactionFormat {
    /// An Anthropic Messages `compaction` content block (on-demand compaction).
    AnthropicCompaction,
    /// The `output` items of the `OpenAI` Responses `POST /responses/compact` endpoint.
    OpenaiResponsesCompact,
}

impl NativeCompactionFormat {
    /// The telemetry and trace name of the format.
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::AnthropicCompaction => "anthropic-compaction",
            Self::OpenaiResponsesCompact => "openai-responses-compact",
        }
    }
}

/// The provider's own compaction of the messages a compaction row replaced: replayed as the head
/// of later requests to the model that produced it, in place of the readable summary.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NativeCompaction {
    pub format: NativeCompactionFormat,
    /// The provider, API and model that produced the payload. Nothing the providers document
    /// says a payload may be replayed to another model, so only that model replays it; every
    /// other request reads the readable summary.
    pub provider: String,
    pub api: String,
    pub model: String,
    /// The provider's payload, kept as received and replayed unchanged.
    pub payload: Value,
    /// The harness text the readable summary carries after the provider's own (the file lists
    /// and the carried state, and on the request the harness digest before them), sent as a user
    /// message right after the payload; empty sends none.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub companion: String,
}

impl UserMessage {
    /// The native compaction this compaction summary message carries, when it carries one.
    #[must_use]
    pub fn native_compaction(&self) -> Option<NativeCompaction> {
        self.rest
            .get(NATIVE_COMPACTION_KEY)
            .and_then(|value| serde_json::from_value(value.clone()).ok())
    }

    /// Attach a native compaction to this compaction summary message.
    pub fn set_native_compaction(&mut self, native: &NativeCompaction) {
        if let Ok(value) = serde_json::to_value(native) {
            self.rest.insert(NATIVE_COMPACTION_KEY.to_string(), value);
        }
    }
}
