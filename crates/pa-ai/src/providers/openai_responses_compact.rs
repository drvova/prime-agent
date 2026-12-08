//! `OpenAI` Responses standalone compaction (provider-native compaction): `POST /responses/compact`
//! over the conversation, its `output` items stored unpruned and replayed as the head of later
//! `input`. The items are opaque (`encrypted_content`), so the session keeps a readable summary of
//! its own beside them. Reference:
//! <https://developers.openai.com/api/reference/resources/responses/methods/compact>.
//!
//! The request carries no `configuration_update` items (the endpoint rejects them, and no
//! provider here sends any), so there is none to strip before compacting or to restore after.

use serde_json::{json, Map, Value};

use crate::env_api_keys::get_env_api_key;
use crate::models::calculate_cost;
use crate::native_compaction::{
    NativeCompaction, NativeCompactionFailure, NativeCompactionFormat, NativeCompactionFuture,
    NativeCompactionOutput, NativeCompactionRequest, NativeCompactionSupport, NativeSummary,
};
use crate::providers::openai_responses::{
    build_headers, get_prompt_cache_retention, get_responses_compat, resolve_cache_retention,
    OpenAIResponsesOptions,
};
use crate::providers::openai_responses_shared::{
    convert_responses_messages, ConvertResponsesMessagesOptions, OPENAI_TOOL_CALL_PROVIDERS,
};
use crate::types::{CacheRetention, Context, Model, OpenAiResponsesCompat, Usage};
use crate::utils_inner::http::{send, RequestOptions};

/// The model families the endpoint's reference names (its `model` enum lists many, including
/// the gpt-5.x, gpt-6.x, gpt-4.1 and o3 families). A model's `compat.supportsNativeCompaction`
/// overrides them either way.
const DOCUMENTED_FAMILIES: &[&str] = &["gpt-5", "gpt-6", "gpt-4.1", "o3"];

/// Standalone compaction for `model`: the catalog's `compat.supportsNativeCompaction` when set,
/// else the documented families on `OpenAI`'s own provider (the endpoint is documented for the
/// `OpenAI` API only).
pub(crate) fn support(model: &Model) -> Option<NativeCompactionSupport> {
    let declared = model.compat.as_ref().and_then(|compat| {
        serde_json::from_value::<OpenAiResponsesCompat>(Value::Object(compat.raw.clone()))
            .ok()
            .and_then(|compat| compat.supports_native_compaction)
    });
    declared
        .unwrap_or_else(|| {
            model.provider == "openai"
                && model.api == super::openai_responses::API_OPENAI_RESPONSES
                && DOCUMENTED_FAMILIES
                    .iter()
                    .any(|family| model.id.starts_with(family))
        })
        .then_some(NativeCompactionSupport {
            format: NativeCompactionFormat::OpenaiResponsesCompact,
            summary: NativeSummary::Opaque,
        })
}

/// Run a standalone compaction of `context`'s messages.
pub(crate) fn compact(
    model: &Model,
    context: &Context,
    request: NativeCompactionRequest,
) -> NativeCompactionFuture {
    let model = model.clone();
    let context = context.clone();
    Box::pin(async move { run(&model, &context, request).await })
}

async fn run(
    model: &Model,
    context: &Context,
    request: NativeCompactionRequest,
) -> Result<NativeCompactionOutput, NativeCompactionFailure> {
    let options = OpenAIResponsesOptions::from_base(request.options.base);
    let api_key = options
        .base
        .api_key
        .clone()
        .or_else(|| get_env_api_key(&model.provider))
        .ok_or_else(|| {
            NativeCompactionFailure::new(format!("No API key for provider: {}", model.provider))
        })?;
    let cache_retention = resolve_cache_retention(options.base.cache_retention);
    let cache_session_id = (cache_retention != CacheRetention::None)
        .then(|| options.base.session_id.clone())
        .flatten();
    let headers = build_headers(model, &api_key, &options, cache_session_id.as_deref());
    let body = compact_body(model, context, cache_session_id.as_deref(), cache_retention);
    let mut response = send(RequestOptions {
        method: reqwest::Method::POST,
        url: format!("{}/responses/compact", model.base_url.trim_end_matches('/')),
        headers,
        body: Some(body.to_string()),
        signal: options.base.signal.clone(),
        timeout_ms: options.base.timeout_ms,
        connection: crate::utils_inner::stream_failure::ConnectionErrorProfile::Sdk,
        transport: crate::utils_inner::http::Transport::Http1,
    })
    .await
    .map_err(|error| NativeCompactionFailure::new(error.to_string()))?;
    let text = response
        .read_all_text()
        .await
        .map_err(|error| NativeCompactionFailure::new(error.to_string()))?;
    let (output, usage) = read_reply(response.status, &text)
        .map_err(|reason| NativeCompactionFailure::new(format!("native compaction: {reason}")))?;
    let mut usage = usage;
    calculate_cost(model, &mut usage, None);
    Ok(NativeCompactionOutput {
        compaction: NativeCompaction {
            format: NativeCompactionFormat::OpenaiResponsesCompact,
            provider: model.provider.clone(),
            api: model.api.clone(),
            model: model.id.clone(),
            payload: output,
            companion: String::new(),
        },
        summary: None,
        usage,
    })
}

/// The compact request: the conversation as `input` items, the system prompt as `instructions`
/// (an `input` system item could come back among the retained items, and later requests send
/// the system prompt again), and the request's prompt-cache key and retention.
fn compact_body(
    model: &Model,
    context: &Context,
    cache_session_id: Option<&str>,
    cache_retention: CacheRetention,
) -> Value {
    let input = convert_responses_messages(
        model,
        context,
        &OPENAI_TOOL_CALL_PROVIDERS,
        ConvertResponsesMessagesOptions::default(),
    );
    let mut body = Map::new();
    body.insert("model".into(), json!(model.id));
    body.insert("input".into(), json!(input));
    if let Some(system_prompt) = &context.system_prompt {
        body.insert("instructions".into(), json!(system_prompt));
    }
    if let Some(session_id) = cache_session_id {
        body.insert("prompt_cache_key".into(), json!(session_id));
    }
    if let Some(retention) =
        get_prompt_cache_retention(&get_responses_compat(model), cache_retention)
    {
        body.insert("prompt_cache_retention".into(), json!(retention));
    }
    Value::Object(body)
}

/// The reply's `output` items (which must hold a `compaction` item) and its token counts, or why
/// it has none.
fn read_reply(status: u16, body: &str) -> Result<(Value, Usage), String> {
    let parsed: Option<Value> = serde_json::from_str(body).ok();
    if status >= 400 {
        let message = parsed
            .as_ref()
            .and_then(|value| value.get("error"))
            .and_then(|error| error.get("message"))
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string();
        return Err(format!("HTTP {status}: {message}"));
    }
    let reply = parsed.ok_or("the reply is not JSON")?;
    let output = reply
        .get("output")
        .and_then(Value::as_array)
        .filter(|items| {
            items
                .iter()
                .any(|item| item.get("type").and_then(Value::as_str) == Some("compaction"))
        })
        .ok_or("the reply's output holds no compaction item")?;
    let usage = reply.get("usage");
    let count = |path: &[&str]| {
        path.iter()
            .fold(usage, |value, key| value.and_then(|value| value.get(*key)))
            .and_then(Value::as_u64)
            .unwrap_or(0)
    };
    let cached = count(&["input_tokens_details", "cached_tokens"]);
    let mut tokens = Usage {
        input: count(&["input_tokens"]).saturating_sub(cached),
        output: count(&["output_tokens"]),
        cache_read: cached,
        ..Usage::default()
    };
    tokens.total_tokens = crate::types::usage_total_tokens(&tokens);
    Ok((Value::Array(output.clone()), tokens))
}

#[cfg(test)]
#[path = "openai_responses_compact_tests.rs"]
mod tests;
