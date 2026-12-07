use std::collections::{BTreeMap, HashMap};

use rand::rngs::StdRng;
use rand::SeedableRng;
use serde_json::{json, Value};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use super::derived::scramble;
use super::descriptor::{self, DeltaMode};
use super::frame::{self, Frame, FrameDecoder, FLAG_COMPRESSED, FLAG_END_STREAM};
use super::generated::uuid_v4;
use super::wire::{self, WireValue};
use super::*;
use crate::event_stream::AssistantMessageEvent;
use crate::types::{Message, Tool, UserMessage, UserMessageContent as UserContent};

const DESCRIPTOR: &str = include_str!("fixtures/descriptor.json");
const RESPONSE_HEX: &str = include_str!("fixtures/response.hex");
const REQUEST_GOLDEN_HEX: &str = include_str!("fixtures/request.golden.hex");
/// A second provider's layout (another service, method and field numbering) that reads every
/// generated source.
const SECOND_DESCRIPTOR: &str = include_str!("fixtures/descriptor.second.json");
const SECOND_REQUEST_GOLDEN_HEX: &str = include_str!("fixtures/request.second.golden.hex");

mod body_values;
mod content_lists;
mod field_types;
mod protocols;
mod response_rules;
mod signing;

/// A request no signature covers, for header tests that sign nothing.
const UNSIGNED: derived::Signing<'static> = derived::Signing {
    method: "POST",
    path: "/",
    query: "",
    body: &[],
};

fn unhex(text: &str) -> Vec<u8> {
    let joined: String = text.split_whitespace().collect();
    hex::decode(joined).expect("fixture hex")
}

fn descriptor_value() -> Value {
    serde_json::from_str(DESCRIPTOR).expect("descriptor fixture")
}

fn model(base_url: &str, descriptor: &Value) -> Model {
    serde_json::from_value(json!({
        "id": "example-model", "name": "Example",
        "api": API_CONNECT_PROTO, "provider": "example-connect",
        "baseUrl": base_url, "reasoning": true,
        "input": ["text"],
        "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0},
        "contextWindow": 128_000, "maxTokens": 4096,
        "compat": {"connect": descriptor},
    }))
    .expect("model")
}

fn context() -> Context {
    Context {
        system_prompt: Some("You are terse.".into()),
        messages: vec![Message::User(UserMessage {
            content: UserContent::Text("Say hello.".into()),
            timestamp: 1,
            rest: serde_json::Map::default(),
        })],
        tools: Some(vec![Tool {
            name: "read".into(),
            description: "Read a file".into(),
            parameters: json!({"type": "object", "properties": {"path": {"type": "string"}}}),
        }]),
    }
}

/// Serve `response` to one request on a local stub, its head carrying `extra_head` (complete
/// header lines), and return the request's headers and body.
async fn stub(
    extra_head: &'static str,
    response: Vec<u8>,
) -> (String, tokio::task::JoinHandle<(String, Vec<u8>)>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        let mut chunk = [0u8; 4096];
        let (body_start, content_length) = loop {
            let read = socket.read(&mut chunk).await.unwrap();
            assert_ne!(read, 0, "request ended before its headers");
            request.extend_from_slice(&chunk[..read]);
            if let Some(pos) = request.windows(4).position(|w| w == b"\r\n\r\n") {
                let content_length = String::from_utf8_lossy(&request[..pos])
                    .lines()
                    .find_map(|line| {
                        let (name, value) = line.split_once(':')?;
                        name.eq_ignore_ascii_case("content-length")
                            .then(|| value.trim().parse::<usize>().unwrap())
                    })
                    // A GET has no body.
                    .unwrap_or(0);
                break (pos + 4, content_length);
            }
        };
        while request.len() < body_start + content_length {
            let read = socket.read(&mut chunk).await.unwrap();
            assert_ne!(read, 0, "request ended before its body");
            request.extend_from_slice(&chunk[..read]);
        }
        let head = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/connect+proto\r\n{extra_head}Content-Length: {}\r\nConnection: close\r\n\r\n",
            response.len()
        );
        socket.write_all(head.as_bytes()).await.unwrap();
        socket.write_all(&response).await.unwrap();
        (
            String::from_utf8_lossy(&request[..body_start]).into_owned(),
            request[body_start..body_start + content_length].to_vec(),
        )
    });
    (format!("http://{addr}"), server)
}

/// Run one request through the shared stream entry against a stub serving `response`.
async fn round_trip(
    response: Vec<u8>,
    descriptor: Value,
) -> (Vec<AssistantMessageEvent>, String, Vec<u8>) {
    round_trip_with_head("", response, descriptor).await
}

/// [`round_trip`] with `extra_head` header lines on the stub's reply.
async fn round_trip_with_head(
    extra_head: &'static str,
    response: Vec<u8>,
    descriptor: Value,
) -> (Vec<AssistantMessageEvent>, String, Vec<u8>) {
    let (base_url, server) = stub(extra_head, response).await;
    let options = StreamOptions {
        api_key: Some("test-key".into()),
        max_tokens: Some(256),
        ..Default::default()
    };
    let events = crate::stream(&model(&base_url, &descriptor), &context(), Some(options))
        .expect("connect-proto is registered")
        .collect()
        .await;
    let (head, body) = server.await.unwrap();
    (events, head, body)
}

fn final_message(events: &[AssistantMessageEvent]) -> &AssistantMessage {
    match events.last().expect("events") {
        AssistantMessageEvent::Done { message, .. } => message,
        AssistantMessageEvent::Error { error, .. } => error,
        other => panic!("the stream ended on {other:?}"),
    }
}

#[test]
fn frames_round_trip_byte_for_byte_for_each_flag() {
    for flags in [0, FLAG_COMPRESSED, FLAG_END_STREAM] {
        let encoded = frame::encode(flags, b"payload");
        let mut decoder = FrameDecoder::default();
        // Fed a byte at a time: a frame is only whole once its last byte arrives.
        let mut frames = Vec::new();
        for byte in &encoded {
            decoder.push(std::slice::from_ref(byte));
            frames.extend(decoder.next_frame().unwrap());
        }
        let expected = Frame {
            flags,
            payload: b"payload".to_vec(),
        };
        assert_eq!(frames, vec![expected.clone()]);
        assert_eq!(frame::encode(expected.flags, &expected.payload), encoded);
        assert_eq!(
            (expected.is_compressed(), expected.is_end_stream()),
            (flags == FLAG_COMPRESSED, flags == FLAG_END_STREAM)
        );
    }
}

#[test]
fn varints_encode_and_decode_at_their_edges() {
    for (value, bytes) in [
        (0, vec![0x00]),
        (127, vec![0x7f]),
        (128, vec![0x80, 0x01]),
        (
            u64::MAX,
            vec![0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01],
        ),
    ] {
        let mut out = Vec::new();
        wire::put_varint(&mut out, value);
        assert_eq!(out, bytes, "{value}");
        let mut pos = 0;
        assert_eq!(
            (wire::get_varint(&bytes, &mut pos).unwrap(), pos),
            (value, bytes.len())
        );
    }
}

#[test]
fn descriptor_errors_name_the_offending_field() {
    let without = |mutate: &dyn Fn(&mut Value)| {
        let mut value = descriptor_value();
        mutate(&mut value);
        descriptor::parse(&value).unwrap_err()
    };
    assert_eq!(
        [
            without(&|value| {
                value.as_object_mut().unwrap().remove("service");
            }),
            without(&|value| value["response"]["textt"] = json!("1")),
            without(&|value| value["request"]["root"] = json!([])),
        ],
        [
            "compat.connect: missing field `service`".to_string(),
            "compat.connect.response: unknown field `textt`, expected one of `text`, `thinking`, `toolCalls`, `usage`, `done`, `deltaMode`, `errorMessage`, `errorCode`, `stopReason`, `headers`, `trailers`".to_string(),
            "compat.connect.request.root: lists no fields".to_string(),
        ]
    );
}

/// The recorded three-frame reply (a text frame, a usage-and-done frame, a clean trailer)
/// replays through the shared stream entry: the request leaves byte-identical to the golden and
/// the reply settles as one text delta and one done, with its usage.
#[tokio::test]
async fn the_recorded_reply_replays_through_the_stream_entry() {
    let (events, head, body) = round_trip(unhex(RESPONSE_HEX), descriptor_value()).await;
    assert_eq!(hex::encode(&body), REQUEST_GOLDEN_HEX.trim());
    let head = head.to_ascii_lowercase();
    assert!(
        head.starts_with("post /example.chat.v1.chatservice/streamchat http/1.1"),
        "{head}"
    );
    for header in [
        "content-type: application/connect+proto",
        "connect-protocol-version: 1",
        "authorization: bearer test-key",
        "x-client-name: prime-agent",
    ] {
        assert!(head.contains(header), "{header} in {head}");
    }
    let deltas: Vec<&str> = events
        .iter()
        .filter_map(|event| match event {
            AssistantMessageEvent::TextDelta { delta, .. } => Some(delta.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(deltas, ["Hello there."]);
    let message = final_message(&events);
    assert_eq!(
        (
            message.stop_reason,
            message.content.clone(),
            message.usage.input,
            message.usage.output,
            message.usage.total_tokens,
        ),
        (
            StopReason::Stop,
            vec![AssistantContent::Text(TextContent {
                text: "Hello there.".into(),
                text_signature: None,
                rest: Map::default(),
            })],
            12,
            3,
            15,
        )
    );
    assert!(matches!(
        events.last(),
        Some(AssistantMessageEvent::Done { .. })
    ));
}

/// An error trailer fails the turn with the trailer's message; a stream that stops with neither
/// a done marker nor a trailer fails too, never settling as an empty turn; so does a compressed
/// frame that is not gzip.
#[tokio::test]
async fn an_error_trailer_or_a_cut_stream_fails_the_turn() {
    let text_frame = unhex(RESPONSE_HEX.lines().next().unwrap());
    let mut errored = text_frame.clone();
    errored.extend(frame::encode(
        FLAG_END_STREAM,
        br#"{"error":{"code":"resource_exhausted","message":"quota spent"}}"#,
    ));
    let mut compressed = text_frame.clone();
    compressed.extend(frame::encode(FLAG_COMPRESSED, b"not gzip"));
    let mut outcomes = Vec::new();
    for response in [errored, text_frame, compressed] {
        let (events, _, _) = round_trip(response, descriptor_value()).await;
        let message = final_message(&events);
        outcomes.push((message.stop_reason, message.error_message.clone()));
    }
    assert_eq!(
        outcomes,
        [
            (
                StopReason::Error,
                Some("Connect stream error: resource_exhausted: quota spent".to_string())
            ),
            (
                StopReason::Error,
                Some(
                    "Connect stream ended without a done marker or an end-of-stream trailer"
                        .to_string()
                )
            ),
            (
                StopReason::Error,
                Some(
                    "Connect frame's gzip payload does not decompress: unexpected end of file"
                        .to_string()
                )
            ),
        ]
    );
}

/// Later layers win, compared case-insensitively: the descriptor's defaults, the model's
/// headers, the caller's (models.json provider then model headers), then the dynamic headers.
#[test]
fn header_layers_merge_in_order() {
    let mut value = descriptor_value();
    value["headers"] = json!({"x-a": "descriptor", "x-b": "descriptor", "x-c": "descriptor"});
    value["dynamicHeaders"] = json!({"x-c": "{{modelId}}", "x-session": "{{sessionId}}"});
    let descriptor = descriptor::parse(&value).unwrap();
    let mut model = model("http://unused", &value);
    model.headers = Some(BTreeMap::from([("X-A".to_string(), "model".to_string())]));
    let options = StreamOptions {
        headers: Some(HashMap::from([("x-b".to_string(), "caller".to_string())])),
        ..Default::default()
    };
    let headers = request_headers(
        &model,
        &descriptor,
        &options,
        "key",
        0,
        &UNSIGNED,
        &mut rand::thread_rng(),
    );
    assert_eq!(
        headers,
        [
            ("authorization", "Bearer key"),
            ("content-type", "application/connect+proto"),
            ("connect-protocol-version", "1"),
            ("connect-accept-encoding", "gzip"),
            ("X-A", "model"),
            ("x-b", "caller"),
            ("x-c", "example-model"),
        ]
        .map(|(name, value)| (name.to_string(), value.to_string()))
    );
}

/// A thinking level reaches the request only through a descriptor field that reads
/// `reasoning`; without one the request is refused before it is sent.
#[tokio::test]
async fn a_thinking_level_without_a_reasoning_field_is_refused() {
    let mut value = descriptor_value();
    value["request"]["root"]
        .as_array_mut()
        .unwrap()
        .retain(|field| field["name"] != "options");
    let options = SimpleStreamOptions {
        base: StreamOptions {
            api_key: Some("test-key".into()),
            ..Default::default()
        },
        reasoning: Some(ModelThinkingLevel::High),
        thinking_budgets: None,
    };
    let message = ConnectProtoProvider
        .stream_simple(
            &model("http://127.0.0.1:9", &value),
            &context(),
            Some(&options),
        )
        .result()
        .await;
    assert_eq!(
        (message.stop_reason, message.error_message),
        (
            StopReason::Error,
            Some("Thinking level \"high\" needs a reasoning control, and this model's compat.connect descriptor has none: add a request field with \"from\": \"reasoning\", or set the thinking level to off".to_string())
        )
    );
}

#[test]
fn cumulative_text_yields_only_its_new_part() {
    let mut channel = Channel::default();
    let pieces: Vec<String> = ["Hel", "Hello", "Hello!"]
        .into_iter()
        .map(|received| {
            channel
                .piece(received.to_string(), DeltaMode::Cumulative, "text")
                .unwrap()
        })
        .collect();
    assert_eq!(pieces, ["Hel", "lo", "!"]);
    assert!(channel
        .piece("Bye".to_string(), DeltaMode::Cumulative, "text")
        .is_err());
}

/// A tool call's argument text may arrive over several frames under one id: the call settles
/// once, with its whole parsed arguments, and the turn stops for tool use.
#[tokio::test]
async fn a_tool_call_streamed_over_frames_settles_whole() {
    let call = |id: &str, name: &str, arguments: &str| {
        let mut call = Vec::new();
        wire::put_len_field(&mut call, 1, id.as_bytes());
        wire::put_len_field(&mut call, 2, name.as_bytes());
        wire::put_len_field(&mut call, 3, arguments.as_bytes());
        let mut message = Vec::new();
        wire::put_len_field(&mut message, 2, &call);
        frame::encode(0, &message)
    };
    let mut response = call("call-1", "read", "{\"path\":");
    response.extend(call("call-1", "", "\"a.txt\"}"));
    response.extend(frame::encode(FLAG_END_STREAM, b"{}"));
    let (events, _, _) = round_trip(response, descriptor_value()).await;
    let message = final_message(&events);
    assert_eq!(
        (message.stop_reason, message.content.clone()),
        (
            StopReason::ToolUse,
            vec![AssistantContent::ToolCall(ToolCall {
                id: "call-1".into(),
                name: "read".into(),
                arguments: json!({"path": "a.txt"}).as_object().unwrap().clone(),
                thought_signature: None,
                rest: Map::default(),
            })]
        )
    );
}

/// The adoption counts see a request and the error trailer that ended it. Other tests in this
/// process send requests too, and only this one takes the counts, so each is at least one.
#[tokio::test]
async fn the_adoption_counts_see_requests_and_error_trailers() {
    let mut response = unhex(RESPONSE_HEX.lines().next().unwrap());
    response.extend(frame::encode(
        FLAG_END_STREAM,
        br#"{"error":{"code":"internal"}}"#,
    ));
    round_trip(response, descriptor_value()).await;
    let stats = take_stats();
    assert!(
        stats.request_count >= 1 && stats.trailer_error_count >= 1,
        "{stats:?}"
    );
}

/// A gzip descriptor sends its request frame compressed, and compressed reply frames (the
/// trailer's too) read as the recorded identity reply does.
#[tokio::test]
async fn gzip_frames_compress_the_request_and_decompress_the_reply() {
    let mut decoder = FrameDecoder::default();
    decoder.push(&unhex(RESPONSE_HEX));
    let mut response = Vec::new();
    while let Some(recorded) = decoder.next_frame().unwrap() {
        response.extend(frame::encode(
            recorded.flags | FLAG_COMPRESSED,
            &frame::gzip(&recorded.payload),
        ));
    }
    let mut value = descriptor_value();
    value["compression"] = json!("gzip");
    let (events, head, body) = round_trip(response, value).await;
    let mut sent = FrameDecoder::default();
    sent.push(&body);
    let sent = sent.next_frame().unwrap().expect("one request frame");
    assert_eq!(
        (
            sent.flags,
            hex::encode(frame::gunzip(&sent.payload).unwrap()),
        ),
        (FLAG_COMPRESSED, REQUEST_GOLDEN_HEX.trim()[10..].to_string(),)
    );
    assert!(
        head.to_ascii_lowercase()
            .contains("connect-content-encoding: gzip"),
        "{head}"
    );
    let message = final_message(&events);
    assert_eq!(
        (
            message.stop_reason,
            message.content.clone(),
            message.usage.total_tokens,
        ),
        (
            StopReason::Stop,
            vec![AssistantContent::Text(TextContent {
                text: "Hello there.".into(),
                text_signature: None,
                rest: Map::default(),
            })],
            15,
        )
    );
}

fn second_descriptor() -> descriptor::Descriptor {
    descriptor::parse(&serde_json::from_str(SECOND_DESCRIPTOR).expect("second descriptor"))
        .expect("the second descriptor validates")
}

/// A user turn, an assistant turn with one tool call, its result, and a closing user turn.
fn second_conversation() -> Vec<Message> {
    serde_json::from_value(json!([
        {"role": "user", "content": "List the files.", "timestamp": 1},
        {"role": "assistant", "api": API_CONNECT_PROTO, "provider": "example-connect",
         "model": "example-model", "usage": Usage::default(), "stopReason": "toolUse",
         "timestamp": 2,
         "content": [
            {"type": "text", "text": "Listing."},
            {"type": "toolCall", "id": "call-1", "name": "ls", "arguments": {"path": "."}}
         ]},
        {"role": "toolResult", "toolCallId": "call-1", "toolName": "ls",
         "content": [{"type": "text", "text": "a.txt"}], "isError": false, "timestamp": 3},
        {"role": "user", "content": "Thanks.", "timestamp": 4}
    ]))
    .expect("conversation")
}

/// Encode the second descriptor's request over `messages` at `now_ms` with `rng`.
fn second_request(messages: &[Message], now_ms: u64, rng: &mut dyn rand::RngCore) -> Vec<u8> {
    let tools = context().tools.unwrap();
    request::encode(
        &second_descriptor().request,
        &request::RequestValues {
            model_id: "example-model",
            system_prompt: Some("You are terse."),
            session_id: None,
            max_tokens: None,
            reasoning: None,
            messages,
            tools: &tools,
            now_ms,
            api_key: None,
            client_version: "0.0.0",
        },
        rng,
    )
    .unwrap()
}

/// Every string at `path` in `body`, in wire order.
fn strings(body: &[u8], path: &[u32]) -> Vec<String> {
    wire::find_all(body, path)
        .unwrap()
        .into_iter()
        .map(|value| match value {
            WireValue::Len(bytes) => String::from_utf8(bytes.to_vec()).unwrap(),
            other => panic!("{path:?} holds {other:?}"),
        })
        .collect()
}

#[test]
fn uuid_v4_is_a_random_rfc_4122_version_4_id() {
    let shape =
        regex::Regex::new("^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
            .unwrap();
    let mut rng = rand::thread_rng();
    let ids: std::collections::BTreeSet<String> = (0..1000).map(|_| uuid_v4(&mut rng)).collect();
    assert_eq!(ids.len(), 1000);
    let malformed: Vec<&String> = ids.iter().filter(|id| !shape.is_match(id)).collect();
    assert!(malformed.is_empty(), "{malformed:?}");
}

/// `uuid` is drawn afresh for each field, `uuidPerItem` once per message, tool call and tool
/// (a nested `message` field reads its item's id), and no generated id is empty or repeats
/// within a request or across two.
#[test]
fn generated_ids_are_unique_per_field_and_per_item() {
    let messages = second_conversation();
    let ids_of = |body: &[u8]| {
        let message_ids = strings(body, &[1, 13]);
        assert_eq!(
            strings(body, &[1, 7, 1]),
            message_ids,
            "meta reads its item's id"
        );
        [
            strings(body, &[23]),
            strings(body, &[24]),
            message_ids,
            strings(body, &[1, 5, 4]),
            strings(body, &[9, 3]),
        ]
        .concat()
    };
    let first = ids_of(&second_request(&messages, 1, &mut rand::thread_rng()));
    let second = ids_of(&second_request(&messages, 1, &mut rand::thread_rng()));
    // A conversation id, a request id, four message ids, one tool call id, one tool id.
    assert_eq!((first.len(), second.len()), (8, 8));
    let all: std::collections::BTreeSet<&String> = first.iter().chain(&second).collect();
    assert_eq!(all.len(), 16, "{first:?} {second:?}");
    assert!(all.iter().all(|id| !id.is_empty()));
}

/// A `timestampMillis` field written as text and one written as a varint carry the same
/// instant: the request's one clock reading.
#[test]
fn timestamp_millis_writes_one_instant_as_text_and_as_a_varint() {
    let body = second_request(
        &second_conversation(),
        1_765_000_000_123,
        &mut rand::thread_rng(),
    );
    assert_eq!(
        (wire::find_all(&body, &[30]).unwrap(), strings(&body, &[31]),),
        (
            vec![WireValue::Varint(1_765_000_000_123)],
            vec!["1765000000123".to_string()],
        )
    );
}

/// A generated source read outside its scope is refused, naming the source and the scope.
#[test]
fn generated_sources_are_refused_outside_their_scope() {
    let refused = |path: &[&str], source: &str| {
        let mut value: Value = serde_json::from_str(SECOND_DESCRIPTOR).unwrap();
        let mut field = &mut value["request"]["root"];
        for key in path {
            field = match key.parse::<usize>() {
                Ok(index) => &mut field[index],
                Err(_) => &mut field[*key],
            };
        }
        field["from"] = json!(source);
        descriptor::parse(&value).unwrap_err()
    };
    assert_eq!(
        [
            refused(&["2", "fields", "0"], "uuid"),
            refused(&["2", "fields", "4", "fields", "0"], "timestampMillis"),
            refused(&["0"], "uuidPerItem"),
        ],
        [
            "compat.connect.request.root[2].fields[0].from: unknown source \"uuid\" in the message scope (expected one of: role, text, thinking, toolCallId, toolName, isError, uuidPerItem)".to_string(),
            "compat.connect.request.root[2].fields[4].fields[0].from: unknown source \"timestampMillis\" in the tool call scope (expected one of: id, name, arguments, uuidPerItem)".to_string(),
            "compat.connect.request.root[0].from: unknown source \"uuidPerItem\" in the request scope (expected one of: modelId, systemPrompt, sessionId, maxTokens, reasoning, uuid, timestampMillis, timestampSeconds, timestampIso8601, sessionUuid)".to_string(),
        ]
    );
}

/// Golden-body gate: the second layout, over a fixed conversation with a fixed clock and a
/// seeded random source, encodes to the committed bytes.
#[test]
fn the_second_layout_encodes_its_generated_values_to_the_golden() {
    let body = second_request(
        &second_conversation(),
        1_765_000_000_123,
        &mut StdRng::seed_from_u64(7),
    );
    assert_eq!(hex::encode(body), SECOND_REQUEST_GOLDEN_HEX.trim());
}

/// `{{checksumScramble}}` against vectors computed outside this code, by a one-off script written
/// from the placeholder's definition alone.
#[test]
fn scramble_matches_independently_computed_vectors() {
    assert_eq!(
        [0, 1_700_000_000_000, 1_765_000_000_123, u64::MAX].map(scramble),
        ["paaoq6-0", "paaotEjt", "paaotV_c", "tXSFKKFR"].map(String::from)
    );
}

/// Golden header gate: the second layout's dynamic headers over a fixed clock and a seeded random
/// source. Every `{{uuid}}` of the request is one id; the key digests are SHA-256 of the key with
/// its salt appended (an empty salt is the plain digest); a request with no session id or no key
/// leaves out the headers that need one.
#[test]
fn derived_headers_fill_from_the_key_the_clock_and_one_request_id() {
    let descriptor = second_descriptor();
    let model = model(
        "http://unused",
        &serde_json::from_str(SECOND_DESCRIPTOR).unwrap(),
    );
    let dynamic = |api_key: &str| {
        let headers = request_headers(
            &model,
            &descriptor,
            &StreamOptions::default(),
            api_key,
            1_765_000_000_123,
            &UNSIGNED,
            &mut StdRng::seed_from_u64(7),
        );
        headers
            .into_iter()
            .filter(|(name, _)| {
                descriptor
                    .dynamic_headers
                    .iter()
                    .any(|(dynamic, _)| dynamic == name)
            })
            .collect::<Vec<_>>()
    };
    let digest = |text: &str| hex::encode(<sha2::Sha256 as sha2::Digest>::digest(text));
    let id = uuid_v4(&mut StdRng::seed_from_u64(7));
    let version = env!("CARGO_PKG_VERSION");
    assert_eq!(
        dynamic("test-key"),
        [
            ("x-key-digest", digest("test-key")),
            ("x-key-digest-plain", digest("test-key")),
            ("x-key-digest-salted", digest("test-keymachineId")),
            ("x-request-id", id.clone()),
            ("x-scramble", "paaotV_c".to_string()),
            ("x-sent-at", "1765000000".to_string()),
            ("x-trace", format!("{id}/{version}")),
        ]
        .map(|(name, value)| (name.to_string(), value))
    );
    assert_ne!(digest("test-key"), digest("test-keymachineId"));
    let without_key: Vec<String> = dynamic("").into_iter().map(|(name, _)| name).collect();
    assert_eq!(
        without_key,
        ["x-request-id", "x-scramble", "x-sent-at", "x-trace"]
    );
}

/// A salted key digest whose salt leaves `[A-Za-z0-9_-]` is refused naming the placeholder, and
/// an unknown placeholder's error lists every one a header may use.
#[test]
fn derived_placeholders_are_checked_at_load() {
    let refused = |template: &str| {
        let mut value: Value = serde_json::from_str(SECOND_DESCRIPTOR).unwrap();
        value["dynamicHeaders"]["x-key-digest"] = json!(template);
        descriptor::parse(&value).unwrap_err()
    };
    assert_eq!(
        [refused("{{sha256ApiKey:a.b}}"), refused("{{cheksumScramble}}")],
        [
            "compat.connect.dynamicHeaders.x-key-digest: placeholder {{sha256ApiKey:a.b}} has a salt outside [A-Za-z0-9_-]".to_string(),
            "compat.connect.dynamicHeaders.x-key-digest: unknown placeholder {{cheksumScramble}} (expected one of {{sessionId}}, {{clientVersion}}, {{modelId}}, {{sha256ApiKey}}, {{uuid}}, {{timestampSeconds}}, {{checksumScramble}}, {{timestampMillis}}, {{timestampIso8601}}, {{sessionUuid}}, {{sha256ApiKey:<salt>}}, {{sha256:<parts>}}, {{hmacSha256:<parts>}})".to_string(),
        ]
    );
}
