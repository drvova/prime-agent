use std::collections::{BTreeMap, HashMap};

use serde_json::{json, Value};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use super::descriptor::{self, DeltaMode};
use super::frame::{self, Frame, FrameDecoder, FLAG_COMPRESSED, FLAG_END_STREAM};
use super::wire;
use super::*;
use crate::event_stream::AssistantMessageEvent;
use crate::types::{Message, Tool, UserMessage, UserMessageContent as UserContent};

const DESCRIPTOR: &str = include_str!("fixtures/descriptor.json");
const RESPONSE_HEX: &str = include_str!("fixtures/response.hex");
const REQUEST_GOLDEN_HEX: &str = include_str!("fixtures/request.golden.hex");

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

/// Serve `response` to one request on a local stub and return the request's headers and body.
async fn stub(response: Vec<u8>) -> (String, tokio::task::JoinHandle<(String, Vec<u8>)>) {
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
                    .expect("POST has a content length");
                break (pos + 4, content_length);
            }
        };
        while request.len() < body_start + content_length {
            let read = socket.read(&mut chunk).await.unwrap();
            assert_ne!(read, 0, "request ended before its body");
            request.extend_from_slice(&chunk[..read]);
        }
        let head = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/connect+proto\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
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
    let (base_url, server) = stub(response).await;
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
            "compat.connect.response: unknown field `textt`, expected one of `text`, `thinking`, `toolCalls`, `usage`, `done`, `deltaMode`".to_string(),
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
    let headers = request_headers(&model, &descriptor, &options, "key");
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
