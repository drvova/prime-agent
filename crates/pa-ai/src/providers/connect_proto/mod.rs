//! The `connect-proto` transport: a Connect-protocol call carrying protobuf messages, driven
//! entirely by the model's `compat.connect` descriptor ([`descriptor`]). The descriptor names the
//! service and method, the headers, the request message's field layout (filled from the
//! conversation in [`request`]) and where a response message keeps its text, thinking, tool
//! calls, usage and done marker. No provider is named in this module: a second Connect provider
//! is a second descriptor.
//!
//! A streaming call sends one enveloped request frame and reads enveloped response frames
//! ([`frame`]) until the end-of-stream trailer; a unary call sends and reads one bare message. An
//! error trailer, or a stream that ends with neither a done marker nor a trailer, fails the turn
//! with that reason rather than settling an empty one.

use std::cell::OnceCell;
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};

use rand::RngCore;

use serde_json::{json, Map, Value};

use crate::env_api_keys::get_env_api_key;
use crate::event_stream::{
    create_assistant_message_event_stream, AssistantMessageEvent, AssistantMessageEventStream,
    AssistantMessageEventWriter,
};
use crate::models::calculate_cost;
use crate::providers::simple_options::build_base_options;
use crate::registry::Provider;
use crate::types::{
    done_reason, error_reason, AssistantContent, AssistantMessage, Context, Model,
    ModelThinkingLevel, SimpleStreamOptions, StopReason, StreamOptions, TextContent,
    ThinkingContent, ToolCall, Usage,
};
use crate::utils_inner::diagnostics::now_ms;
use crate::utils_inner::http::{send_bytes, RequestOptions, Transport};
use crate::utils_inner::json_parse::{parse_streaming_json, StreamingJsonAccumulator};
use crate::utils_inner::stream_failure::{
    record_stream_failure, ConnectionErrorProfile, ProviderError, ProviderHttpError,
};

mod derived;
mod descriptor;
mod frame;
mod generated;
mod request;
mod wire;

#[cfg(test)]
mod tests;

use descriptor::{
    Auth, Compression, DeltaMode, Descriptor, MetaSpec, NumberPath, ResponseSpec, Source,
};

pub const API_CONNECT_PROTO: &str = "connect-proto";

/// Check a `compat.connect` descriptor the way a request reads it.
///
/// # Errors
///
/// The first problem found, naming its key by path under `compat.connect`.
pub fn validate_descriptor(descriptor: &Value) -> Result<(), String> {
    descriptor::parse(descriptor).map(drop).inspect_err(|_| {
        DESCRIPTOR_ERRORS.fetch_add(1, Ordering::Relaxed);
    })
}

/// Counts for the adoption telemetry: primitives only, never a service name, a header, or
/// anything a request or reply carried.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct ConnectStats {
    /// Requests sent.
    pub request_count: u64,
    /// Streams an end-of-stream trailer ended with an error.
    pub trailer_error_count: u64,
    /// Reply frames that arrived compressed.
    pub gzip_frame_count: u64,
    /// Descriptors refused, at a models load or at a request.
    pub descriptor_error_count: u64,
    /// Requests whose body carried a generated value (`uuid`, `uuidPerItem`, `timestampMillis`).
    pub generated_value_request_count: u64,
    /// Requests with a dynamic header derived from the key, the clock or a random id.
    pub derived_header_request_count: u64,
    /// Requests whose descriptor uses a fixed, sfixed, sint, float or double field, a repeated scalar, a map, a `oneof`, or a typed usage count.
    pub field_type_request_count: u64,
    /// Requests whose descriptor uses a `default`, a `template`, a clock format (`timestampSeconds`, `timestampIso8601`) or `sessionUuid`.
    pub body_value_request_count: u64,
    /// Requests whose descriptor signs a header (`{{sha256:…}}`, `{{hmacSha256:…}}`) or names its own `auth`.
    pub signed_request_count: u64,
    /// Requests whose descriptor iterates a message's `images` or `blocks`.
    pub content_list_request_count: u64,
    /// Requests whose descriptor reads an error or stop reason path, text over several paths, or response headers or trailers.
    pub response_rule_request_count: u64,
}

static REQUESTS: AtomicU64 = AtomicU64::new(0);
static TRAILER_ERRORS: AtomicU64 = AtomicU64::new(0);
static GZIP_FRAMES: AtomicU64 = AtomicU64::new(0);
static DESCRIPTOR_ERRORS: AtomicU64 = AtomicU64::new(0);
static GENERATED_VALUE_REQUESTS: AtomicU64 = AtomicU64::new(0);
static DERIVED_HEADER_REQUESTS: AtomicU64 = AtomicU64::new(0);
static FIELD_TYPE_REQUESTS: AtomicU64 = AtomicU64::new(0);

static BODY_VALUE_REQUESTS: AtomicU64 = AtomicU64::new(0);

static SIGNED_REQUESTS: AtomicU64 = AtomicU64::new(0);

static CONTENT_LIST_REQUESTS: AtomicU64 = AtomicU64::new(0);

static RESPONSE_RULE_REQUESTS: AtomicU64 = AtomicU64::new(0);

/// Take (and reset) the counts since the last take.
#[must_use]
pub fn take_stats() -> ConnectStats {
    ConnectStats {
        request_count: REQUESTS.swap(0, Ordering::Relaxed),
        trailer_error_count: TRAILER_ERRORS.swap(0, Ordering::Relaxed),
        gzip_frame_count: GZIP_FRAMES.swap(0, Ordering::Relaxed),
        descriptor_error_count: DESCRIPTOR_ERRORS.swap(0, Ordering::Relaxed),
        generated_value_request_count: GENERATED_VALUE_REQUESTS.swap(0, Ordering::Relaxed),
        derived_header_request_count: DERIVED_HEADER_REQUESTS.swap(0, Ordering::Relaxed),
        field_type_request_count: FIELD_TYPE_REQUESTS.swap(0, Ordering::Relaxed),
        body_value_request_count: BODY_VALUE_REQUESTS.swap(0, Ordering::Relaxed),
        signed_request_count: SIGNED_REQUESTS.swap(0, Ordering::Relaxed),
        content_list_request_count: CONTENT_LIST_REQUESTS.swap(0, Ordering::Relaxed),
        response_rule_request_count: RESPONSE_RULE_REQUESTS.swap(0, Ordering::Relaxed),
    }
}

/// A request's options: the shared stream options and, from `stream_simple`, the reasoning level
/// the descriptor's `reasoning` source carries.
#[derive(Clone, Default)]
pub(crate) struct ConnectOptions {
    pub base: StreamOptions,
    pub reasoning: Option<ModelThinkingLevel>,
}

/// Registry provider for the `connect-proto` API.
pub struct ConnectProtoProvider;

impl Provider for ConnectProtoProvider {
    fn api(&self) -> &str {
        API_CONNECT_PROTO
    }

    fn stream(
        &self,
        model: &Model,
        context: &Context,
        options: Option<&StreamOptions>,
    ) -> AssistantMessageEventStream {
        stream_connect(
            model,
            context,
            ConnectOptions {
                base: options.cloned().unwrap_or_default(),
                reasoning: None,
            },
        )
    }

    fn stream_simple(
        &self,
        model: &Model,
        context: &Context,
        options: Option<&SimpleStreamOptions>,
    ) -> AssistantMessageEventStream {
        let api_key = options
            .and_then(|options| options.base.api_key.clone())
            .filter(|key| !key.is_empty())
            .or_else(|| get_env_api_key(&model.provider));
        stream_connect(
            model,
            context,
            ConnectOptions {
                base: build_base_options(model, options, api_key.as_deref()),
                reasoning: options
                    .and_then(|options| options.reasoning)
                    .map(|level| pa_types::ai::clamp_thinking_level(model, level)),
            },
        )
    }
}

fn stream_connect(
    model: &Model,
    context: &Context,
    options: ConnectOptions,
) -> AssistantMessageEventStream {
    let model = model.clone();
    let context = context.clone();
    let (writer, reader) = create_assistant_message_event_stream();
    tokio::spawn(async move {
        let mut output = AssistantMessage {
            content: Vec::new(),
            api: API_CONNECT_PROTO.to_string(),
            provider: model.provider.clone(),
            model: model.id.clone(),
            response_model: None,
            response_id: None,
            diagnostics: None,
            usage: Usage::default(),
            stop_reason: StopReason::Stop,
            stop_reason_raw: None,
            error_message: None,
            timestamp: now_ms(),
            rest: Map::default(),
        };
        let mut state = StreamState::default();
        match run_stream(&model, &context, &options, &mut state, &mut output, &writer).await {
            Ok(()) => {
                writer.push(AssistantMessageEvent::Done {
                    reason: done_reason(output.stop_reason),
                    message: output,
                });
                writer.end(None);
            }
            Err(error) => {
                state.settle_tool_calls(&mut output);
                output.stop_reason = if error == ProviderError::Aborted {
                    StopReason::Aborted
                } else {
                    StopReason::Error
                };
                output.error_message = Some(error.to_string());
                record_stream_failure(
                    (&model.provider, &model.id, &model.api),
                    &mut output,
                    &error,
                );
                writer.push(AssistantMessageEvent::Error {
                    reason: error_reason(output.stop_reason),
                    error: output.clone(),
                });
                writer.end(Some(output));
            }
        }
    });
    reader
}

/// The request's headers, later entries replacing earlier ones of the same name (compared
/// case-insensitively): the transport's defaults (the key as the descriptor's `auth` says, a
/// bearer `authorization` by default; the descriptor's content type,
/// the Connect protocol version, the encodings it reads and the one its request is sent in), the
/// descriptor's `headers`, the model's own headers, the
/// caller's headers (models.json provider `headers`, then the model's), then the descriptor's
/// `dynamicHeaders` with their placeholders filled ([`derived::fill_template`]) from the
/// request's clock reading `now_ms` and random source `rng`, and the signatures over `signing`
/// (the request as sent: these headers are computed after its body). A dynamic header whose
/// placeholder has no value on this request (no session id, no API key) is left out.
pub(crate) fn request_headers(
    model: &Model,
    descriptor: &Descriptor,
    options: &StreamOptions,
    api_key: &str,
    now_ms: u64,
    signing: &derived::Signing<'_>,
    rng: &mut dyn RngCore,
) -> Vec<(String, String)> {
    let mut headers: Vec<(String, String)> = Vec::new();
    let mut set = |name: &str, value: String| {
        headers.retain(|(existing, _)| !existing.eq_ignore_ascii_case(name));
        headers.push((name.to_string(), value));
    };
    match &descriptor.auth {
        Auth::Bearer => set("authorization", format!("Bearer {api_key}")),
        Auth::Header { name, scheme } if scheme.is_empty() => set(name, api_key.to_string()),
        Auth::Header { name, scheme } => set(name, format!("{scheme} {api_key}")),
        Auth::None => {}
    }
    set("content-type", descriptor.content_type.clone());
    set("connect-protocol-version", "1".to_string());
    match (descriptor.streaming, descriptor.compression) {
        (true, Compression::Identity) => {
            set("connect-accept-encoding", "gzip".to_string());
        }
        (true, Compression::Gzip) => {
            set("connect-accept-encoding", "gzip".to_string());
            set("connect-content-encoding", "gzip".to_string());
        }
        (false, Compression::Gzip) => set("content-encoding", "gzip".to_string()),
        (false, Compression::Identity) => {}
    }
    for (name, value) in &descriptor.headers {
        set(name, value.clone());
    }
    for (name, value) in model.headers.iter().flatten() {
        set(name, value.clone());
    }
    let mut caller: Vec<(&String, &String)> = options.headers.iter().flatten().collect();
    caller.sort();
    for (name, value) in caller {
        set(name, value.clone());
    }
    let values = derived::HeaderValues {
        session_id: options.session_id.as_deref(),
        client_version: env!("CARGO_PKG_VERSION"),
        model_id: &model.id,
        api_key: Some(api_key).filter(|key| !key.is_empty()),
        now_ms,
        signing: Some(signing),
    };
    let uuid = OnceCell::new();
    for (name, template) in &descriptor.dynamic_headers {
        let value = derived::fill_template(template, &values, &uuid, rng);
        if !value.is_empty() {
            set(name, value);
        }
    }
    headers
}

#[expect(
    clippy::too_many_lines,
    reason = "one function per provider stream: the request, the reply's status, then its body"
)]
async fn run_stream(
    model: &Model,
    context: &Context,
    options: &ConnectOptions,
    state: &mut StreamState,
    output: &mut AssistantMessage,
    writer: &AssistantMessageEventWriter,
) -> Result<(), ProviderError> {
    let descriptor = descriptor::from_compat(model.compat.as_ref().map(|compat| &compat.raw))
        .map_err(|error| {
            DESCRIPTOR_ERRORS.fetch_add(1, Ordering::Relaxed);
            ProviderError::Message(error)
        })?;
    let reasoning = options
        .reasoning
        .filter(|level| *level != ModelThinkingLevel::Off);
    if let Some(level) = reasoning {
        if !descriptor.reads(|source| source == Source::Reasoning) {
            return Err(ProviderError::Message(format!(
                "Thinking level \"{}\" needs a reasoning control, and this model's compat.connect descriptor has none: add a request field with \"from\": \"reasoning\", or set the thinking level to off",
                level.wire_name()
            )));
        }
    }
    let api_key = options
        .base
        .api_key
        .clone()
        .filter(|key| !key.is_empty())
        .or_else(|| get_env_api_key(&model.provider));
    // A descriptor whose auth is `none` authenticates by its signature (or not at all).
    let api_key = match (api_key, &descriptor.auth) {
        (Some(key), _) => key,
        (None, Auth::None) => String::new(),
        (None, Auth::Bearer | Auth::Header { .. }) => {
            return Err(ProviderError::Message(format!(
                "No API key for provider: {}",
                model.provider
            )))
        }
    };
    // One clock reading and one random source per request: every generated value comes from
    // these.
    let request_ms = now_ms();
    let message = request::encode(
        &descriptor.request,
        &request::RequestValues {
            model_id: &model.id,
            system_prompt: context.system_prompt.as_deref(),
            session_id: options.base.session_id.as_deref(),
            max_tokens: options.base.max_tokens,
            reasoning: reasoning.map(ModelThinkingLevel::wire_name),
            messages: &request::conversation(model, context),
            tools: context.tools.as_deref().unwrap_or_default(),
            now_ms: request_ms,
            api_key: Some(api_key.as_str()).filter(|key| !key.is_empty()),
            client_version: env!("CARGO_PKG_VERSION"),
        },
        &mut rand::thread_rng(),
    )
    .map_err(ProviderError::Message)?;
    let body = match (descriptor.streaming, descriptor.compression) {
        (true, Compression::Identity) => frame::encode(0, &message),
        (true, Compression::Gzip) => frame::encode(frame::FLAG_COMPRESSED, &frame::gzip(&message)),
        (false, Compression::Identity) => message,
        (false, Compression::Gzip) => frame::gzip(&message),
    };
    if let Some(on_payload) = &options.base.on_payload {
        // The hook sees the request as the transport sends it; a JSON replacement has no
        // protobuf form, so the transport keeps its own body.
        let _ = on_payload(
            json!({
                "service": descriptor.service,
                "method": descriptor.method,
                "bodyHex": hex::encode(&body),
            }),
            model,
        );
    }
    let url = format!(
        "{}/{}/{}",
        model.base_url.trim_end_matches('/'),
        descriptor.service,
        descriptor.method
    );
    REQUESTS.fetch_add(1, Ordering::Relaxed);
    if descriptor.reads(Source::is_generated) {
        GENERATED_VALUE_REQUESTS.fetch_add(1, Ordering::Relaxed);
    }
    if descriptor.derives_headers() {
        DERIVED_HEADER_REQUESTS.fetch_add(1, Ordering::Relaxed);
    }
    if descriptor.uses_field_types() {
        FIELD_TYPE_REQUESTS.fetch_add(1, Ordering::Relaxed);
    }
    if descriptor.uses_body_values() {
        BODY_VALUE_REQUESTS.fetch_add(1, Ordering::Relaxed);
    }
    if descriptor.signs_or_sets_auth() {
        SIGNED_REQUESTS.fetch_add(1, Ordering::Relaxed);
    }
    if descriptor.iterates_content() {
        CONTENT_LIST_REQUESTS.fetch_add(1, Ordering::Relaxed);
    }
    if descriptor.reads_response_rules() {
        RESPONSE_RULE_REQUESTS.fetch_add(1, Ordering::Relaxed);
    }
    let parsed = url::Url::parse(&url)
        .map_err(|error| ProviderError::Message(format!("Connect URL {url}: {error}")))?;
    let headers = request_headers(
        model,
        &descriptor,
        &options.base,
        &api_key,
        request_ms,
        &derived::Signing {
            method: "POST",
            path: parsed.path(),
            query: parsed.query().unwrap_or_default(),
            body: &body,
        },
        &mut rand::thread_rng(),
    );
    let mut response = send_bytes(
        RequestOptions {
            method: reqwest::Method::POST,
            url,
            headers,
            body: None,
            signal: options.base.signal.clone(),
            timeout_ms: options.base.timeout_ms,
            connection: ConnectionErrorProfile::Sdk,
            transport: Transport::H2Alpn,
        },
        body,
    )
    .await?;
    if let Some(on_response) = &options.base.on_response {
        on_response(
            crate::types::ProviderResponse {
                status: response.status,
                headers: response.headers.clone().into_iter().collect(),
            },
            model,
        );
    }
    if response.status != 200 {
        let body = response.read_all_text().await.unwrap_or_default();
        return Err(http_error(response.status, &body, &response.headers));
    }
    writer.push(AssistantMessageEvent::Start {
        partial: output.clone(),
    });
    let spec = &descriptor.response;
    read_meta(
        &spec.headers,
        |name| response.headers.get(name).cloned(),
        "header",
        model,
        output,
    )
    .map_err(ProviderError::Message)?;
    if descriptor.streaming {
        let mut decoder = frame::FrameDecoder::default();
        let mut ended = false;
        'body: while let Some(chunk) = response.next_bytes().await? {
            decoder.push(&chunk);
            while let Some(frame) = decoder.next_frame().map_err(ProviderError::Message)? {
                let end_stream = frame.is_end_stream();
                let payload = if frame.is_compressed() {
                    GZIP_FRAMES.fetch_add(1, Ordering::Relaxed);
                    if let Some(encoding) = response
                        .headers
                        .get("connect-content-encoding")
                        .filter(|encoding| !encoding.eq_ignore_ascii_case("gzip"))
                    {
                        return Err(ProviderError::Message(format!(
                            "Connect frame is compressed with \"{encoding}\", and this transport reads gzip"
                        )));
                    }
                    frame::gunzip(&frame.payload).map_err(ProviderError::Message)?
                } else {
                    frame.payload
                };
                if end_stream {
                    if let Some(error) =
                        frame::trailer_error(&payload).map_err(ProviderError::Message)?
                    {
                        TRAILER_ERRORS.fetch_add(1, Ordering::Relaxed);
                        return Err(ProviderError::Message(format!(
                            "Connect stream error: {error}"
                        )));
                    }
                    let metadata =
                        frame::trailer_metadata(&payload).map_err(ProviderError::Message)?;
                    read_meta(
                        &spec.trailers,
                        |name| metadata.get(name).cloned(),
                        "trailer",
                        model,
                        output,
                    )
                    .map_err(ProviderError::Message)?;
                    ended = true;
                    break 'body;
                }
                state
                    .handle(&payload, spec, model, output, writer)
                    .map_err(ProviderError::Message)?;
            }
        }
        if !ended && decoder.pending() > 0 {
            return Err(ProviderError::Message(format!(
                "Connect stream ended inside a frame ({} bytes left over)",
                decoder.pending()
            )));
        }
        if !ended && !state.done {
            return Err(ProviderError::Message(
                "Connect stream ended without a done marker or an end-of-stream trailer"
                    .to_string(),
            ));
        }
    } else {
        let mut message = Vec::new();
        while let Some(chunk) = response.next_bytes().await? {
            message.extend_from_slice(&chunk);
        }
        state
            .handle(&message, spec, model, output, writer)
            .map_err(ProviderError::Message)?;
    }
    if !descriptor.streaming {
        // A unary call's trailers are its response headers prefixed `trailer-`.
        read_meta(
            &spec.trailers,
            |name| response.headers.get(&format!("trailer-{name}")).cloned(),
            "trailer",
            model,
            output,
        )
        .map_err(ProviderError::Message)?;
    }
    state.finish(output, writer);
    Ok(())
}

/// A non-200 reply: Connect sends its error as a JSON `{"code", "message"}` body.
fn http_error(status: u16, body: &str, headers: &HashMap<String, String>) -> ProviderError {
    let detail = serde_json::from_str::<Value>(body)
        .ok()
        .filter(Value::is_object)
        .map_or_else(
            || body.trim().to_string(),
            |error| frame::error_text(&error),
        );
    ProviderError::Http(ProviderHttpError {
        message: format!("Connect error ({status}): {detail}"),
        status: Some(status),
        body: Some(body.to_string()),
        headers: headers.clone(),
        request_id: None,
        sdk_name: None,
        retry_after_ms: None,
        provider_error_type: None,
    })
}

/// `"<code>: <message>"`, either alone, or `None` when neither has a value.
fn joined_error(code: Option<String>, message: Option<String>) -> Option<String> {
    match (code, message) {
        (Some(code), Some(message)) => Some(format!("{code}: {message}")),
        (Some(text), None) | (None, Some(text)) => Some(text),
        (None, None) => None,
    }
}

/// Usage counts read from a reply: each replaces the one held, and the cost is recomputed.
fn set_usage(
    input: Option<u64>,
    output_tokens: Option<u64>,
    model: &Model,
    output: &mut AssistantMessage,
) {
    if input.is_some() || output_tokens.is_some() {
        output.usage.input = input.unwrap_or(output.usage.input);
        output.usage.output = output_tokens.unwrap_or(output.usage.output);
        output.usage.total_tokens = output.usage.input.saturating_add(output.usage.output);
        calculate_cost(model, &mut output.usage, None);
    }
}

/// What the response headers (or trailers, `what`) carry by name: an error ends the stream with
/// it, a usage count (decimal) replaces the one held.
fn read_meta(
    meta: &MetaSpec,
    lookup: impl Fn(&str) -> Option<String>,
    what: &str,
    model: &Model,
    output: &mut AssistantMessage,
) -> Result<(), String> {
    let get = |name: &Option<String>| {
        name.as_deref()
            .and_then(&lookup)
            .filter(|value| !value.is_empty())
    };
    if let Some(error) = joined_error(get(&meta.error_code), get(&meta.error_message)) {
        return Err(format!("Connect response error: {error}"));
    }
    let count = |name: &Option<String>| {
        get(name)
            .map(|value| {
                value.trim().parse::<u64>().map_err(|_| {
                    format!(
                        "Connect response {what} {} is \"{value}\", not a count",
                        name.as_deref().unwrap_or_default()
                    )
                })
            })
            .transpose()
    };
    set_usage(
        count(&meta.usage_input)?,
        count(&meta.usage_output)?,
        model,
        output,
    );
    Ok(())
}

/// A usage count at its path: varints for a plain path, the declared type (packed or not) for a
/// typed one.
fn usage_count(message: &[u8], usage: &NumberPath) -> Result<Option<u64>, String> {
    let Some(wire) = usage.wire else {
        return wire::last_varint_at(message, &usage.path);
    };
    wire::last_number_at(message, &usage.path, wire)?
        .map(|count| {
            u64::try_from(count).map_err(|_| {
                format!(
                    "Connect response usage count at path {} is {count}, not a count",
                    wire::path_text(&usage.path)
                )
            })
        })
        .transpose()
}

/// What one text channel (text or thinking) has received, for the cumulative mode's diff.
#[derive(Default)]
struct Channel {
    seen: String,
}

impl Channel {
    /// The new part of `received`: all of it in delta mode, the part past what was already seen
    /// in cumulative mode.
    fn piece(&mut self, received: String, mode: DeltaMode, what: &str) -> Result<String, String> {
        match mode {
            DeltaMode::Delta => Ok(received),
            DeltaMode::Cumulative => {
                let Some(piece) = received.strip_prefix(self.seen.as_str()) else {
                    return Err(format!(
                        "Connect response {what} is not cumulative: it does not extend the {what} received so far"
                    ));
                };
                let piece = piece.to_string();
                self.seen = received;
                Ok(piece)
            }
        }
    }
}

enum OpenBlock {
    Text(usize),
    Thinking(usize),
}

/// The stream's progress: the block being written, the tool calls by id, and whether the done
/// marker arrived.
#[derive(Default)]
struct StreamState {
    open: Option<OpenBlock>,
    text: Channel,
    thinking: Channel,
    tool_calls: Vec<(String, usize, StreamingJsonAccumulator)>,
    done: bool,
    /// The stop reason a reply's mapped `stopReason` gave, which wins over the tool-call default.
    stop: Option<StopReason>,
}

impl StreamState {
    fn handle(
        &mut self,
        message: &[u8],
        spec: &ResponseSpec,
        model: &Model,
        output: &mut AssistantMessage,
        writer: &AssistantMessageEventWriter,
    ) -> Result<(), String> {
        if let Some(path) = &spec.thinking {
            let received = wire::strings_at(message, path)?;
            if !received.is_empty() {
                let piece = self.thinking.piece(received, spec.delta_mode, "thinking")?;
                self.append(&piece, true, output, writer);
            }
        }
        let code = spec
            .error_code
            .as_ref()
            .map(|path| wire::last_scalar_text_at(message, path))
            .transpose()?
            .flatten();
        let error = spec
            .error_message
            .as_ref()
            .map(|path| wire::strings_at(message, path))
            .transpose()?
            .filter(|text| !text.is_empty());
        if let Some(error) = joined_error(code, error) {
            return Err(format!("Connect response error: {error}"));
        }
        let mut received = String::new();
        for path in &spec.text {
            received.push_str(&wire::strings_at(message, path)?);
        }
        if !received.is_empty() {
            let piece = self.text.piece(received, spec.delta_mode, "text")?;
            self.append(&piece, false, output, writer);
        }
        if let Some(calls) = &spec.tool_calls {
            for value in wire::find_all(message, &calls.path)? {
                let wire::WireValue::Len(call) = value else {
                    continue;
                };
                let id = wire::strings_at(call, &calls.id)?;
                let name = wire::strings_at(call, &calls.name)?;
                let arguments = wire::strings_at(call, &calls.arguments)?;
                self.tool_call(id, name, &arguments, output, writer);
            }
        }
        let input = spec
            .usage_input
            .as_ref()
            .map(|usage| usage_count(message, usage))
            .transpose()?
            .flatten();
        let output_tokens = spec
            .usage_output
            .as_ref()
            .map(|usage| usage_count(message, usage))
            .transpose()?
            .flatten();
        set_usage(input, output_tokens, model, output);
        if let Some(stop) = &spec.stop_reason {
            if let Some(raw) = wire::last_scalar_text_at(message, &stop.path)? {
                match stop.map.get(&raw) {
                    Some(StopReason::Error) => {
                        return Err(format!(
                            "Connect response stopped with an error (stop reason \"{raw}\")"
                        ))
                    }
                    Some(reason) => self.stop = Some(*reason),
                    None => {}
                }
                output.stop_reason_raw = Some(raw);
            }
        }
        if let Some(path) = &spec.done {
            if !wire::find_all(message, path)?.is_empty() {
                self.done = true;
            }
        }
        Ok(())
    }

    fn close_open_block(
        &mut self,
        output: &AssistantMessage,
        writer: &AssistantMessageEventWriter,
    ) {
        match self.open.take() {
            Some(OpenBlock::Text(index)) => {
                if let Some(AssistantContent::Text(block)) = output.content.get(index) {
                    writer.push(AssistantMessageEvent::TextEnd {
                        content_index: index as u64,
                        content: block.text.clone(),
                        partial: output.clone(),
                    });
                }
            }
            Some(OpenBlock::Thinking(index)) => {
                if let Some(AssistantContent::Thinking(block)) = output.content.get(index) {
                    writer.push(AssistantMessageEvent::ThinkingEnd {
                        content_index: index as u64,
                        content: block.thinking.clone(),
                        partial: output.clone(),
                    });
                }
            }
            None => {}
        }
    }

    /// Append a piece of text or thinking, opening its block when another one is open.
    fn append(
        &mut self,
        piece: &str,
        thinking: bool,
        output: &mut AssistantMessage,
        writer: &AssistantMessageEventWriter,
    ) {
        if piece.is_empty() {
            return;
        }
        let index = match (&self.open, thinking) {
            (Some(OpenBlock::Thinking(index)), true) | (Some(OpenBlock::Text(index)), false) => {
                *index
            }
            (Some(OpenBlock::Text(_) | OpenBlock::Thinking(_)) | None, _) => {
                self.close_open_block(output, writer);
                let index = output.content.len();
                if thinking {
                    output
                        .content
                        .push(AssistantContent::Thinking(ThinkingContent {
                            thinking: String::new(),
                            thinking_signature: None,
                            redacted: None,
                            rest: Map::default(),
                        }));
                    self.open = Some(OpenBlock::Thinking(index));
                    writer.push(AssistantMessageEvent::ThinkingStart {
                        content_index: index as u64,
                        partial: output.clone(),
                    });
                } else {
                    output.content.push(AssistantContent::Text(TextContent {
                        text: String::new(),
                        text_signature: None,
                        rest: Map::default(),
                    }));
                    self.open = Some(OpenBlock::Text(index));
                    writer.push(AssistantMessageEvent::TextStart {
                        content_index: index as u64,
                        partial: output.clone(),
                    });
                }
                index
            }
        };
        match &mut output.content[index] {
            AssistantContent::Thinking(block) => block.thinking.push_str(piece),
            AssistantContent::Text(block) => block.text.push_str(piece),
            AssistantContent::ToolCall(_) => {}
        }
        let delta = piece.to_string();
        writer.push(if thinking {
            AssistantMessageEvent::ThinkingDelta {
                content_index: index as u64,
                delta,
                partial: output.clone(),
            }
        } else {
            AssistantMessageEvent::TextDelta {
                content_index: index as u64,
                delta,
                partial: output.clone(),
            }
        });
    }

    /// A tool call fragment: a new id opens a call, a repeated (or empty) id continues the call
    /// it names (or the latest one) with more argument text.
    fn tool_call(
        &mut self,
        id: String,
        name: String,
        arguments: &str,
        output: &mut AssistantMessage,
        writer: &AssistantMessageEventWriter,
    ) {
        let existing = if id.is_empty() {
            self.tool_calls.len().checked_sub(1)
        } else {
            self.tool_calls
                .iter()
                .position(|(known, _, _)| *known == id)
        };
        let slot = if let Some(slot) = existing {
            slot
        } else {
            self.close_open_block(output, writer);
            let index = output.content.len();
            output.content.push(AssistantContent::ToolCall(ToolCall {
                id: id.clone(),
                name: String::new(),
                arguments: Map::default(),
                thought_signature: None,
                rest: Map::default(),
            }));
            writer.push(AssistantMessageEvent::ToolcallStart {
                content_index: index as u64,
                partial: output.clone(),
            });
            self.tool_calls
                .push((id, index, StreamingJsonAccumulator::default()));
            self.tool_calls.len() - 1
        };
        let (_, index, accumulator) = &mut self.tool_calls[slot];
        let parsed = accumulator.append(arguments);
        if let AssistantContent::ToolCall(block) = &mut output.content[*index] {
            if !name.is_empty() {
                block.name = name;
            }
            if let Some(Value::Object(parsed)) = parsed {
                block.arguments = parsed;
            }
        }
        writer.push(AssistantMessageEvent::ToolcallDelta {
            content_index: *index as u64,
            delta: arguments.to_string(),
            partial: output.clone(),
        });
    }

    /// Give each tool call its full parsed arguments (on an error, before the message settles).
    fn settle_tool_calls(&self, output: &mut AssistantMessage) {
        for (_, index, accumulator) in &self.tool_calls {
            if let Some(AssistantContent::ToolCall(block)) = output.content.get_mut(*index) {
                if let Value::Object(parsed) = parse_streaming_json(Some(accumulator.text())) {
                    block.arguments = parsed;
                }
            }
        }
    }

    fn finish(&mut self, output: &mut AssistantMessage, writer: &AssistantMessageEventWriter) {
        self.close_open_block(output, writer);
        self.settle_tool_calls(output);
        for (_, index, _) in &self.tool_calls {
            if let Some(AssistantContent::ToolCall(call)) = output.content.get(*index) {
                writer.push(AssistantMessageEvent::ToolcallEnd {
                    content_index: *index as u64,
                    tool_call: call.clone(),
                    partial: output.clone(),
                });
            }
        }
        if let Some(stop) = self.stop {
            output.stop_reason = stop;
        } else if !self.tool_calls.is_empty() {
            output.stop_reason = StopReason::ToolUse;
        }
    }
}
