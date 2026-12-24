//! Anthropic on-demand compaction (provider-native compaction): the summary request
//! (`compaction: {type: "summarize"}` under the `compact-2026-09-04` beta), the outcomes the
//! documentation names, and the replay of the stored `compaction` block as the first message of
//! later requests. Reference: <https://platform.claude.com/docs/en/build-with-claude/compaction-on-demand>.

use serde_json::{json, Map, Value};

use crate::env_api_keys::get_env_api_key;
use crate::models::calculate_cost;
use crate::native_compaction::{
    NativeCompaction, NativeCompactionFailure, NativeCompactionFormat, NativeCompactionFuture,
    NativeCompactionOutput, NativeCompactionRequest, NativeCompactionSupport, NativeSummary,
};
use crate::providers::anthropic::params::build_params;
use crate::providers::anthropic::{
    build_request_headers, get_cache_control, simple_anthropic_options, AnthropicOptions,
};
use crate::types::{AnthropicMessagesCompat, Context, Model, Usage};
use crate::utils_inner::http::{send, RequestOptions};

/// The beta the summary request and every later request that carries the block send; without it
/// the API answers 400.
pub(crate) const COMPACTION_BETA: &str = "compact-2026-09-04";

/// The documented ceiling on `instructions`, in characters.
const MAX_INSTRUCTIONS_CHARS: usize = 16_384;

/// Appended to the instructions for the one retry the documentation prescribes after a summary
/// request that stopped to call a tool.
const NO_TOOLS_INSTRUCTION: &str =
    "\n\nDo not call any tools. Write the summary of the conversation above as text.";

/// The models the compaction documentation lists as supported on the Claude API. A model's
/// `compat.supportsNativeCompaction` overrides the list either way.
const DOCUMENTED_MODELS: &[&str] = &[
    "claude-fable-5-2",
    "claude-mythos-5-2",
    "claude-fable-5-1",
    "claude-mythos-5-1",
    "claude-fable-5",
    "claude-mythos-5",
    "claude-mythos-preview",
    "claude-opus-5-5",
    "claude-opus-5",
    "claude-sonnet-5-5",
    "claude-sonnet-5",
    "claude-haiku-5-5",
    "claude-opus-4-8",
    "claude-opus-4-7",
    "claude-opus-4-6",
    "claude-sonnet-4-6",
];

/// On-demand compaction for `model`: the catalog's `compat.supportsNativeCompaction` when set,
/// else the documented models on Anthropic's own provider (the other platforms' lists are not
/// documented, so they are off unless the catalog turns them on).
pub(crate) fn support(model: &Model) -> Option<NativeCompactionSupport> {
    let declared = model.compat.as_ref().and_then(|compat| {
        serde_json::from_value::<AnthropicMessagesCompat>(Value::Object(compat.raw.clone()))
            .ok()
            .and_then(|compat| compat.supports_native_compaction)
    });
    declared
        .unwrap_or_else(|| {
            model.provider == "anthropic" && DOCUMENTED_MODELS.contains(&model.id.as_str())
        })
        .then_some(NativeCompactionSupport {
            format: NativeCompactionFormat::AnthropicCompaction,
            summary: NativeSummary::Readable,
        })
}

/// The stored block this request replays as its first message, if any.
pub(crate) fn replayed(model: &Model, context: &Context) -> Option<NativeCompaction> {
    crate::native_compaction::replayed(model, context, support(model))
}

/// Add `beta` to the request's `anthropic-beta` header (comma-joined, once).
pub(crate) fn add_beta(headers: &mut Vec<(String, String)>, beta: &str) {
    match headers
        .iter_mut()
        .find(|(name, _)| name.eq_ignore_ascii_case("anthropic-beta"))
    {
        Some((_, value)) => {
            if !value.split(',').any(|feature| feature.trim() == beta) {
                if !value.trim().is_empty() {
                    value.push(',');
                }
                value.push_str(beta);
            }
        }
        None => headers.push(("anthropic-beta".into(), beta.into())),
    }
}

/// Run an on-demand compaction of `context`'s messages.
pub(crate) fn compact(
    model: &Model,
    context: &Context,
    request: NativeCompactionRequest,
) -> NativeCompactionFuture {
    let model = model.clone();
    let context = context.clone();
    Box::pin(async move { run(&model, &context, request).await })
}

/// What one summary request's reply asks for next.
#[derive(Debug, PartialEq)]
enum Verdict {
    /// The block, and its readable content.
    Compacted {
        block: Value,
        summary: String,
    },
    /// A no-summary outcome or error the documentation says to retry, adjusted so.
    Retry(Adjust, String),
    Fail(String),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Adjust {
    /// `529 overloaded_error` with `compaction_unavailable`: the same request again.
    Same,
    /// `stop_reason: max_tokens`: a larger `max_tokens`.
    LargerOutput,
    /// `stop_reason: tool_use`: instructions not to call tools.
    NoTools,
}

async fn run(
    model: &Model,
    context: &Context,
    request: NativeCompactionRequest,
) -> Result<NativeCompactionOutput, NativeCompactionFailure> {
    if context.messages.is_empty() {
        return Err(NativeCompactionFailure::new(
            "native compaction needs at least one message",
        ));
    }
    let api_key = request
        .options
        .base
        .api_key
        .clone()
        .or_else(|| get_env_api_key(&model.provider))
        .ok_or_else(|| {
            NativeCompactionFailure::new(format!("No API key for provider: {}", model.provider))
        })?;
    let mut options = simple_anthropic_options(model, Some(&request.options), &api_key)
        .map_err(NativeCompactionFailure::new)?;
    // Blank instructions are not sent (the API's own summary prompt applies); instructions past
    // the documented ceiling are not cut, which could drop what the user asked for: the session
    // writes its own summary, which follows them whole.
    let mut instructions = request
        .instructions
        .filter(|instructions| !instructions.trim().is_empty());
    if instructions
        .as_ref()
        .is_some_and(|instructions| instructions.chars().count() > MAX_INSTRUCTIONS_CHARS)
    {
        return Err(NativeCompactionFailure::new(format!(
            "native compaction: the instructions exceed {MAX_INSTRUCTIONS_CHARS} characters"
        )));
    }
    let mut billed: Option<Usage> = None;
    let mut retried = false;
    loop {
        let (verdict, usage) = attempt(model, context, &options, instructions.as_deref()).await;
        // Token counts sum over the attempts; the total is priced once.
        if let Some(usage) = usage {
            let total = billed.get_or_insert_with(Usage::default);
            total.input = total.input.saturating_add(usage.input);
            total.output = total.output.saturating_add(usage.output);
            total.cache_read = total.cache_read.saturating_add(usage.cache_read);
            total.cache_write = total.cache_write.saturating_add(usage.cache_write);
            total.total_tokens = crate::types::usage_total_tokens(total);
            calculate_cost(model, total, None);
        }
        let reason = match verdict {
            Verdict::Compacted { block, summary } => {
                return Ok(NativeCompactionOutput {
                    compaction: NativeCompaction {
                        format: NativeCompactionFormat::AnthropicCompaction,
                        provider: model.provider.clone(),
                        api: model.api.clone(),
                        model: model.id.clone(),
                        payload: block,
                        companion: String::new(),
                    },
                    summary: Some(summary),
                    usage: billed.unwrap_or_default(),
                });
            }
            Verdict::Retry(adjust, reason) if !retried => {
                retried = true;
                match adjusted(model, &mut options, &mut instructions, adjust) {
                    Ok(()) => continue,
                    Err(refusal) => format!("{reason}; {refusal}"),
                }
            }
            Verdict::Retry(_, reason) | Verdict::Fail(reason) => reason,
        };
        return Err(NativeCompactionFailure {
            message: format!("native compaction: {reason}"),
            usage: billed,
        });
    }
}

/// Apply one retry's adjustment, or say why it cannot apply.
fn adjusted(
    model: &Model,
    options: &mut AnthropicOptions,
    instructions: &mut Option<String>,
    adjust: Adjust,
) -> Result<(), String> {
    match adjust {
        Adjust::Same => Ok(()),
        Adjust::LargerOutput => {
            let current = options.base.max_tokens.unwrap_or(model.max_tokens / 3);
            if model.max_tokens <= current {
                return Err("the output budget is already the model's maximum".into());
            }
            options.base.max_tokens = Some(model.max_tokens);
            Ok(())
        }
        Adjust::NoTools => {
            // Instructions replace the API's own summary prompt entirely, so a retry that has
            // none of ours to extend would lose the summary prompt.
            let Some(current) = instructions.as_ref() else {
                return Err("no summary instructions to extend".into());
            };
            let extended = format!("{current}{NO_TOOLS_INSTRUCTION}");
            if extended.chars().count() > MAX_INSTRUCTIONS_CHARS {
                return Err("the instructions are at their limit".into());
            }
            *instructions = Some(extended);
            Ok(())
        }
    }
}

/// One summary request: its verdict and what it billed.
async fn attempt(
    model: &Model,
    context: &Context,
    options: &AnthropicOptions,
    instructions: Option<&str>,
) -> (Verdict, Option<Usage>) {
    let api_key = options.base.api_key.clone().unwrap_or_default();
    let (mut headers, is_oauth) = build_request_headers(
        model,
        &api_key,
        options.interleaved_thinking.unwrap_or(true),
        // The reply is not streamed, so no tool input streams either.
        false,
        options.base.headers.as_ref(),
        options.base.session_id.as_deref(),
    );
    add_beta(&mut headers, COMPACTION_BETA);
    let (_retention, cache_control) = get_cache_control(model, options.base.cache_retention);
    let mut params = build_params(
        model,
        context,
        is_oauth,
        Some(options),
        cache_control.as_ref(),
    );
    summary_request_params(&mut params, instructions);
    let response = send(RequestOptions {
        method: reqwest::Method::POST,
        url: format!("{}/v1/messages", model.base_url.trim_end_matches('/')),
        headers,
        body: Some(params.to_string()),
        signal: options.base.signal.clone(),
        timeout_ms: options.base.timeout_ms,
        connection: crate::utils_inner::stream_failure::ConnectionErrorProfile::Sdk,
        transport: crate::utils_inner::http::Transport::Http1,
    })
    .await;
    let mut response = match response {
        Ok(response) => response,
        Err(error) => return (Verdict::Fail(error.to_string()), None),
    };
    let body = match response.read_all_text().await {
        Ok(body) => body,
        Err(error) => return (Verdict::Fail(error.to_string()), None),
    };
    read_reply(response.status, &body)
}

/// The normal request, made a summary request: unstreamed, with what the documentation says a
/// summary request rejects taken out, and the `compaction` field.
fn summary_request_params(params: &mut Value, instructions: Option<&str>) {
    let Some(params) = params.as_object_mut() else {
        return;
    };
    params.insert("stream".into(), json!(false));
    params.remove("stop_sequences");
    params.remove("context_management");
    let forced_tool = params
        .get("tool_choice")
        .and_then(|choice| choice.get("type"))
        .and_then(Value::as_str)
        .is_some_and(|kind| kind == "any" || kind == "tool");
    if forced_tool {
        params.remove("tool_choice");
    }
    if let Some(Value::Object(output_config)) = params.get_mut("output_config") {
        output_config.remove("format");
        if let Some(Value::Object(task_budget)) = output_config.get_mut("task_budget") {
            task_budget.remove("remaining");
            if task_budget.is_empty() {
                output_config.remove("task_budget");
            }
        }
        if output_config.is_empty() {
            params.remove("output_config");
        }
    }
    let mut compaction = Map::new();
    compaction.insert("type".into(), json!("summarize"));
    if let Some(instructions) = instructions {
        compaction.insert("instructions".into(), json!(instructions));
    }
    params.insert("compaction".into(), Value::Object(compaction));
}

/// The verdict on one reply, and what it billed.
fn read_reply(status: u16, body: &str) -> (Verdict, Option<Usage>) {
    let parsed: Option<Value> = serde_json::from_str(body).ok();
    if status >= 400 {
        let error = parsed.as_ref().and_then(|value| value.get("error"));
        let field = |name: &str| {
            error
                .and_then(|error| error.get(name))
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_string()
        };
        let code = error
            .and_then(|error| error.get("details"))
            .and_then(|details| details.get("error_code"))
            .and_then(Value::as_str);
        let reason = format!(
            "HTTP {status} {}: {}",
            field("type"),
            code.map_or_else(|| field("message"), str::to_string)
        );
        let verdict = if status == 529 && code == Some("compaction_unavailable") {
            Verdict::Retry(Adjust::Same, reason)
        } else {
            Verdict::Fail(reason)
        };
        return (verdict, None);
    }
    let Some(reply) = parsed else {
        return (Verdict::Fail("the reply is not JSON".into()), None);
    };
    let usage = reply_usage(&reply);
    let block = reply
        .get("content")
        .and_then(Value::as_array)
        .and_then(|content| {
            content
                .iter()
                .find(|block| block.get("type").and_then(Value::as_str) == Some("compaction"))
        });
    let summary = block
        .and_then(|block| block.get("content"))
        .and_then(Value::as_str)
        .filter(|summary| !summary.trim().is_empty());
    let signed = block
        .and_then(|block| block.get("signature"))
        .and_then(Value::as_str)
        .is_some_and(|signature| !signature.is_empty());
    if let (Some(block), Some(summary), true) = (block, summary, signed) {
        return (
            Verdict::Compacted {
                block: block.clone(),
                summary: summary.to_string(),
            },
            Some(usage),
        );
    }
    let stop_reason = reply
        .get("stop_reason")
        .and_then(Value::as_str)
        .unwrap_or("none");
    let reason = format!("no compaction block (stop_reason {stop_reason})");
    let verdict = match stop_reason {
        "max_tokens" => Verdict::Retry(Adjust::LargerOutput, reason),
        "tool_use" => Verdict::Retry(Adjust::NoTools, reason),
        // `model_context_window_exceeded` says to retry with fewer messages, but the block
        // replaces exactly the messages it summarized, so the session's own summary (which
        // fits its request to the window) takes over; `refusal` and `end_turn` continue without
        // one, and so does any outcome the documentation does not name.
        _ => Verdict::Fail(reason),
    };
    (verdict, Some(usage))
}

/// The reply's billed token counts: the documented `usage.iterations[]` entries summed (the
/// top-level counts are 0 for a summary request), else the top-level counts.
fn reply_usage(reply: &Value) -> Usage {
    let usage = reply.get("usage");
    let count = |entry: &Value, field: &str| entry.get(field).and_then(Value::as_u64).unwrap_or(0);
    let entries: Vec<&Value> = match usage
        .and_then(|usage| usage.get("iterations"))
        .and_then(Value::as_array)
    {
        Some(iterations) if !iterations.is_empty() => iterations.iter().collect(),
        _ => usage.into_iter().collect(),
    };
    let mut total = Usage::default();
    for entry in entries {
        total.input = total.input.saturating_add(count(entry, "input_tokens"));
        total.output = total.output.saturating_add(count(entry, "output_tokens"));
        total.cache_read = total
            .cache_read
            .saturating_add(count(entry, "cache_read_input_tokens"));
        total.cache_write = total
            .cache_write
            .saturating_add(count(entry, "cache_creation_input_tokens"));
    }
    total.total_tokens = crate::types::usage_total_tokens(&total);
    total
}

#[cfg(test)]
#[path = "compaction_tests.rs"]
mod tests;
