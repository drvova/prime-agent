//! Records what this crate's functions answer, for the Odin packages that take over from it:
//! `cargo test -p pa-ai record_calls -- --ignored`. A test, because most of them are the crate's
//! own.
//!
//! `odin/<package>/testdata/calls.json` holds, by function, what it is `given`. This fills in
//! each `answer`.

use std::collections::{BTreeMap, HashMap};
use std::path::Path;

use pa_types::session_scope::{self, SessionScope};
use serde::de::DeserializeOwned;
use serde_json::{json, Map, Value};
use tokio_util::sync::CancellationToken;

use crate::billing::{self, BillingInputs, Credential, KeyShape};
use crate::cache_pricing;
use crate::image_limits;
use crate::loop_guard::{self, ArmedLoopGuard, StreamLoopGuard};
use crate::providers::{simple_options, transform_messages};
use crate::types::{AssistantMessage, AssistantMessageEvent, DoneStopReason, Model, StopReason};
use crate::utils_inner::stream_failure::{
    self as failure, ConnectionErrorKind, ConnectionErrorProfile, H2Failure, OpenStreamBlock,
    ProviderConnectionError, ProviderError, ProviderHttpError, ProviderWsTransportError,
    StreamFailureError, StreamFailureInfo, StreamFailureKind,
};
use crate::utils_inner::{hash, json_parse, overflow, sse};

fn read<T: DeserializeOwned>(value: &Value) -> T {
    serde_json::from_value(value.clone()).unwrap_or_else(|error| panic!("{value}: {error}"))
}

fn text(value: &Value) -> &str {
    value
        .as_str()
        .unwrap_or_else(|| panic!("not a text: {value}"))
}

fn number(value: &Value) -> u64 {
    value
        .as_u64()
        .unwrap_or_else(|| panic!("not a number: {value}"))
}

fn status(value: &Value) -> Option<u16> {
    value
        .as_u64()
        .map(|status| u16::try_from(status).expect("a status"))
}

fn http_answer(name: &str, given: &Value) -> Value {
    assert_eq!(name, "events");
    let mut decoder = sse::SseDecoder::new();
    let mut events = Vec::new();
    for piece in read::<Vec<String>>(given) {
        events.extend(decoder.push_text(&piece));
    }
    events.extend(decoder.finish());
    json!(events
        .iter()
        .map(|event| json!([event.event, event.data, event.raw.join("\n")]))
        .collect::<Vec<_>>())
}

fn partial_answer(name: &str, given: &Value) -> Value {
    match name {
        "repair" => json!(json_parse::repair_json(text(given))),
        "parse_cut" => {
            json_parse::parse_partial_json(text(given)).map_or(Value::Null, |value| json!([value]))
        }
        "parse" => json_parse::parse_streaming_json(Some(text(given))),
        "stream" => {
            let mut streamed = json_parse::StreamingJsonAccumulator::default();
            let mut told: Vec<Value> = read::<Vec<String>>(given)
                .iter()
                .map(|delta| {
                    streamed
                        .append(delta)
                        .map_or(Value::Null, |value| json!([value]))
                })
                .collect();
            for _ in 0..2 {
                told.push(streamed.flush().map_or(Value::Null, |value| json!([value])));
            }
            json!(told)
        }
        // Which of many like deltas are parsed.
        "parsed_at" => {
            let (first, delta, count): (String, String, usize) = read(given);
            let mut streamed = json_parse::StreamingJsonAccumulator::default();
            streamed.append(&first);
            let parsed: Vec<usize> = (0..count)
                .filter(|_| streamed.append(&delta).is_some())
                .collect();
            json!([parsed, streamed.flush().is_some()])
        }
        _ => panic!("no such function: {name}"),
    }
}

/// Everything a failure is told as.
fn told(error: &ProviderError) -> Value {
    json!([
        error.to_string(),
        failure::format_stream_failure_message(error),
        failure::extract_stream_failure_info(error),
        failure::diagnostic_error_info(error),
    ])
}

fn told_settled(failed: StreamFailureError) -> Value {
    told(&ProviderError::StreamFailure(failed))
}

fn failure_kind(name: &str) -> StreamFailureKind {
    use StreamFailureKind as Kind;
    [
        Kind::Refusal,
        Kind::Safety,
        Kind::PaymentRequired,
        Kind::Overloaded,
        Kind::RateLimit,
        Kind::ServerError,
        Kind::Auth,
        Kind::Permission,
        Kind::InvalidRequest,
        Kind::MalformedResponse,
        Kind::StreamDrop,
        Kind::RepetitionLoop,
        Kind::Unknown,
    ]
    .into_iter()
    .find(|kind| json!(kind) == name)
    .expect("a kind of failure")
}

fn credential(name: &str) -> Credential {
    match name {
        "none" => Credential::None,
        "key" => Credential::ApiKey {
            shape: KeyShape::Metered,
        },
        "subscriptionToken" => Credential::ApiKey {
            shape: KeyShape::AnthropicSubscriptionToken,
        },
        "signIn" => Credential::OAuth,
        "tokenExchange" => Credential::TokenExchange,
        _ => panic!("no such credential: {name}"),
    }
}

fn failure_answer(name: &str, given: &Value) -> Value {
    let maybe_text = |key: &str| given[key].as_str().map(str::to_owned);
    match name {
        "classify_failure" => json!(failure::classify_stream_failure(
            given[0].as_str(),
            status(&given[1])
        )),
        "failure_message" => {
            let info = StreamFailureInfo {
                kind: failure_kind(text(&given["kind"])),
                provider_error_type: maybe_text("providerErrorType"),
                status: status(&given["status"]),
                request_id: maybe_text("requestId"),
                retry_after_ms: None,
                raw: None,
            };
            json!(failure::stream_failure_message(
                &info,
                given["detail"].as_str()
            ))
        }
        "stop_reason_failure" => told_settled(failure::stream_failure_from_stop_reason(
            given[0].as_str(),
            given[1].as_str(),
        )),
        "dropped_stream" => told_settled(failure::stream_drop_failure(match given.as_str() {
            Some("thinking") => OpenStreamBlock::Thinking,
            Some("text") => OpenStreamBlock::Text,
            Some("toolCall") => OpenStreamBlock::ToolCall,
            Some(other) => panic!("no such block: {other}"),
            None => OpenStreamBlock::None,
        })),
        "shortened_payload" => {
            let (unit, count): (String, usize) = read(given);
            json!(failure::truncate_raw_payload(&unit.repeat(count)))
        }
        "retry_after" => json!(failure::parse_retry_after_ms(&read::<
            HashMap<String, String>,
        >(given))),
        "reset_wait" => json!(failure::parse_reset_ms(text(given))),
        "limit_report" => json!(crate::admission::parse_limit_report(&read(given))),
        "text_says_overflow" => json!(overflow::error_message_has_overflow(text(given))),
        "is_context_overflow" => json!(overflow::is_context_overflow(
            &read(&given[0]),
            given[1].as_u64()
        )),
        _ => transport_answer(name, given),
    }
}

fn transport_answer(name: &str, given: &Value) -> Value {
    let maybe_text = |key: &str| given[key].as_str().map(str::to_owned);
    match name {
        "http_failure" => {
            let headers: HashMap<String, String> = read(&given["headers"]);
            let body = text(&given["body"]);
            let code = status(&given["status"]);
            let Some(message) = maybe_text("message") else {
                return told(&ProviderError::from_http_status_body(
                    code.expect("a status"),
                    body,
                    headers,
                ));
            };
            told(&ProviderError::Http(ProviderHttpError {
                message,
                status: code,
                body: Some(body.to_owned()),
                headers,
                request_id: maybe_text("requestId"),
                sdk_name: maybe_text("name"),
                retry_after_ms: given["retryAfterMs"].as_u64(),
                provider_error_type: maybe_text("code"),
            }))
        }
        "connection_failure" => {
            let (host, port) = ("bedrock.example".to_owned(), 443);
            told(&ProviderError::Connection(ProviderConnectionError {
                kind: match text(&given[1]) {
                    "refused" => ConnectionErrorKind::Connect,
                    "timedOut" => ConnectionErrorKind::Timeout,
                    "reset" => ConnectionErrorKind::Reset,
                    other => panic!("no such cause: {other}"),
                },
                profile: match text(&given[0]) {
                    "sdk" => ConnectionErrorProfile::Sdk,
                    "rawFetch" => ConnectionErrorProfile::RawFetch,
                    "mistralSdk" => ConnectionErrorProfile::MistralSdk,
                    "awsHttp1" => ConnectionErrorProfile::AwsHttp1 { host, port },
                    "awsHttp2" => ConnectionErrorProfile::AwsHttp2 { host, port },
                    other => panic!("no such profile: {other}"),
                },
                cause: "the cause".to_owned(),
            }))
        }
        "http2_failure" => {
            let detail = text(&given[1]);
            let failed = match text(&given[0]) {
                "streamReset" => H2Failure::StreamReset {
                    nghttp2_code: detail.to_owned(),
                },
                "sessionClosed" => H2Failure::SessionClosed {
                    code: detail.parse().expect("a code"),
                },
                "canceled" => H2Failure::Canceled,
                "protocol" => H2Failure::Protocol,
                other => panic!("no such failure: {other}"),
            };
            let in_body = given[2].as_bool().expect("a flag");
            told(&ProviderError::Connection(ProviderConnectionError {
                kind: if in_body {
                    ConnectionErrorKind::H2MidStream(failed)
                } else {
                    ConnectionErrorKind::H2Request(failed)
                },
                profile: ConnectionErrorProfile::AwsHttp2 {
                    host: String::new(),
                    port: 0,
                },
                cause: String::new(),
            }))
        }
        "socket_failure" => told(&ProviderError::Transport(ProviderWsTransportError {
            message: text(&given[0]).to_owned(),
            close_code: status(&given[1]),
        })),
        "text_failure" => told(&ProviderError::Message(text(given).to_owned())),
        "abort" => told(&ProviderError::Aborted),
        _ => request_answer(name, given),
    }
}

fn request_answer(name: &str, given: &Value) -> Value {
    match name {
        "classify_billing" => json!(billing::classify(&BillingInputs {
            provider: text(&given[0]),
            base_url: text(&given[1]),
            credential: credential(text(&given[2])),
            catalog_cost: &read(&given[3]),
            recorded_cost: given[4].as_f64().expect("a cost"),
        })),
        "image_limits" => {
            let limits = image_limits::image_limits(text(given));
            json!([
                limits.max_images,
                limits.max_image_bytes,
                limits.max_request_image_bytes
            ])
        }
        "image_tokens" => {
            let (api, width, height): (String, u32, u32) = read(given);
            json!(image_limits::image_tokens(&api, width, height))
        }
        "has_standard_cache_prices" => {
            json!(cache_pricing::has_standard_anthropic_cache_pricing(&read(
                given
            )))
        }
        "cache_prices" => {
            let duration = if given[1] == "long" { "1h" } else { "5m" };
            let input = given[0].as_f64().expect("a price");
            let written = given[2].as_object().map(|_| read(&given[2]));
            json!([
                cache_pricing::get_anthropic_cache_costs(input, duration).0,
                cache_pricing::get_anthropic_cache_write_cost(input, duration, written.as_ref()),
            ])
        }
        "default_max_tokens" => json!(simple_options::default_request_max_tokens(&read(given))),
        "room_for_thinking" => {
            let budgets = given[3].as_object().map(|_| read(&given[3]));
            simple_options::adjust_max_tokens_for_thinking(
                number(&given[0]),
                number(&given[1]),
                read(&given[2]),
                budgets.as_ref(),
            )
            .map_or_else(|problem| json!(problem), |room| json!(room))
        }
        "key_variables" => json!(crate::env_api_keys::get_api_key_env_vars(text(given))),
        "keys" => {
            let _scope = scope_of(&given[1]);
            let provider = text(&given[0]);
            json!([
                crate::env_api_keys::find_env_keys(provider),
                crate::env_api_keys::get_env_api_key(provider),
                crate::env_api_keys::get_env_api_key_pool(provider),
            ])
        }
        "filled_base_url" => {
            let _scope = scope_of(&given[1]);
            match crate::base_url::resolve_placeholders(text(&given[0])) {
                Ok(url) => json!([url]),
                Err(problem) => json!(problem),
            }
        }
        "short_hash" => json!(hash::short_hash(text(given))),
        "replayable" => {
            let mut answer = json!(transform_messages::transform_messages_with_normalizer(
                &read::<Vec<_>>(&given[0]),
                &read(&given[1]),
                &|id, _, _| Some(id.replace('|', "_")),
            ));
            // What stands in for a result is of the moment it is made.
            for message in answer.as_array_mut().expect("messages") {
                if message["content"][0]["text"] == "No result provided" {
                    message["timestamp"] = json!(0);
                }
            }
            answer
        }
        "name_calls" => {
            let mut message: AssistantMessage = read(given);
            transform_messages::repair_unnamed_tool_calls(&mut message);
            json!(message)
        }
        "guard_level" => json!(loop_guard::default_level(text(given))),
        "guard" => guard(given),
        _ => panic!("no such function: {name}"),
    }
}

fn scope_of(variables: &Value) -> session_scope::ScopeGuard {
    let mut set: BTreeMap<String, String> = read(variables);
    // No other variable of the process, and no file of it, is asked.
    set.entry("HOME".to_owned())
        .or_insert_with(|| "/nowhere".to_owned());
    let hidden = std::env::vars()
        .map(|(name, _)| name)
        .filter(|name| !set.contains_key(name))
        .collect();
    session_scope::enter(Some(SessionScope::new(
        "s".to_owned(),
        "/".into(),
        set.into_iter().collect(),
        hidden,
    )))
}

/// The events `[kind, text, times]` through a guard, each text cut into deltas of `size` bytes:
/// which of them it cut the stream at and what it settled as, or null.
fn guard(given: &Value) -> Value {
    let model: Model = read(&json!({
        "id": "faux-1", "name": "faux", "api": "faux", "provider": "faux",
        "baseUrl": "http://localhost:0", "reasoning": false, "input": ["text"],
        "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0},
        "contextWindow": 128_000, "maxTokens": 16_384,
    }));
    let partial: AssistantMessage = read(&json!({
        "content": [{"type": "text", "text": "so far"}], "api": "faux",
        "provider": "faux", "model": "faux-1", "stopReason": "stop", "timestamp": 0,
        "usage": {
            "input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "totalTokens": 0,
            "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "total": 0},
        },
    }));
    let size = usize::try_from(number(&given["size"])).expect("a size");
    let level = StreamLoopGuard::new(read(&given["level"])).expect("a level that watches");
    let cancel = CancellationToken::new();
    let mut armed = ArmedLoopGuard::new(level, cancel.clone(), &model);
    let mut seen = 0;
    let mut screen = |event: AssistantMessageEvent| -> Option<Value> {
        seen += 1;
        let AssistantMessageEvent::Error { mut error, .. } = armed.screen(event) else {
            assert!(!cancel.is_cancelled());
            return None;
        };
        assert!(cancel.is_cancelled() && error.stop_reason == StopReason::Error);
        for diagnostic in error.diagnostics.iter_mut().flatten() {
            diagnostic.timestamp = 0;
        }
        Some(json!([seen, error]))
    };
    for row in given["events"].as_array().expect("events") {
        let (kind, passage, times): (String, String, usize) = read(row);
        let partial = partial.clone();
        let content_index = 0;
        let whole = passage.repeat(times);
        let mut rest = whole.as_str();
        while !rest.is_empty() && (kind == "text" || kind == "thinking") {
            let mut cut = rest.len().min(size);
            while !rest.is_char_boundary(cut) {
                cut += 1;
            }
            let delta = rest[..cut].to_owned();
            rest = &rest[cut..];
            let partial = partial.clone();
            let cut_at = screen(if kind == "text" {
                AssistantMessageEvent::TextDelta {
                    content_index,
                    delta,
                    partial,
                }
            } else {
                AssistantMessageEvent::ThinkingDelta {
                    content_index,
                    delta,
                    partial,
                }
            });
            if let Some(cut_at) = cut_at {
                return cut_at;
            }
        }
        let cut_at = match kind.as_str() {
            "text" | "thinking" => None,
            "thinking_end" => screen(AssistantMessageEvent::ThinkingEnd {
                content_index,
                content: String::new(),
                partial,
            }),
            "call" => screen(AssistantMessageEvent::ToolcallStart {
                content_index,
                partial,
            }),
            "done" => screen(AssistantMessageEvent::Done {
                reason: DoneStopReason::Stop,
                message: partial,
            }),
            other => panic!("no such event: {other}"),
        };
        if let Some(cut_at) = cut_at {
            return cut_at;
        }
    }
    Value::Null
}

/// Runs one of a package's functions on what it was given.
type Answer = fn(&str, &Value) -> Value;

/// The compiled catalog as `odin/ai/catalog.json` has it: a model a line, by provider and id.
fn catalog() -> String {
    let models: Vec<String> = crate::models_generated::get_providers()
        .into_iter()
        .flat_map(crate::models_generated::get_models)
        .map(|model| json!(model).to_string())
        .collect();
    format!("[\n{}\n]\n", models.join(",\n"))
}

#[test]
#[ignore = "writes the recordings the Odin packages are tested with"]
fn record_calls() {
    let odin = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../odin");
    std::fs::write(odin.join("ai/catalog.json"), catalog()).expect("the catalog is written");
    let packages: [(&str, Answer); 3] = [
        ("http", http_answer),
        ("json/partial", partial_answer),
        ("providers", failure_answer),
    ];
    for (package, answer) in packages {
        let path = odin.join(package).join("testdata/calls.json");
        let given: Map<String, Value> =
            serde_json::from_slice(&std::fs::read(&path).expect("the calls are there"))
                .expect("the calls are JSON");
        let functions: Vec<String> = given
            .iter()
            .map(|(name, calls)| {
                let calls: Vec<String> = calls
                    .as_array()
                    .expect("a list of calls")
                    .iter()
                    .map(|call| {
                        let given = &call["given"];
                        let recorded = json!({"given": given, "answer": answer(name, given)});
                        format!("    {recorded}")
                    })
                    .collect();
                format!("  {}: [\n{}\n  ]", json!(name), calls.join(",\n"))
            })
            .collect();
        std::fs::write(&path, format!("{{\n{}\n}}\n", functions.join(",\n")))
            .expect("the recording is written");
    }
}
