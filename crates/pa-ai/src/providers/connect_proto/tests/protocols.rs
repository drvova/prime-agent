//! The wire protocols: a unary call in JSON, a GET, gRPC-Web, and a full-duplex call that sends
//! each tool result as a later message on the stream it keeps open.

use serde_json::{json, Map, Value};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use super::{
    context, descriptor, descriptor_value, final_message, model, round_trip, unhex,
    REQUEST_GOLDEN_HEX, RESPONSE_HEX,
};
use crate::providers::connect_proto::*;
use crate::types::{Message, ToolResultMessage};

// Each computed by a standalone script from the plan and the protocol specifications.
const UNARY_JSON_GOLDEN: &str = include_str!("../fixtures/request.unary.golden.json");
const GET_TARGET_GOLDEN: &str = include_str!("../fixtures/request.get.golden.txt");
const GRPC_WEB_HEX: &str = include_str!("../fixtures/response.grpcweb.hex");
const BIDI_FOLLOW_UP_HEX: &str = include_str!("../fixtures/request.bidi.followup.golden.hex");
const BIDI_REPLIES_HEX: &str = include_str!("../fixtures/response.bidi.hex");

/// The recorded descriptor on `protocol`, without its explicit `streaming` and `contentType`
/// (the protocol's defaults).
fn with_protocol(protocol: &str) -> Value {
    let mut value = descriptor_value();
    let object = value.as_object_mut().unwrap();
    object.remove("streaming");
    object.remove("contentType");
    value["protocol"] = json!(protocol);
    value
}

fn text_of(message: &AssistantMessage) -> String {
    message
        .content
        .iter()
        .filter_map(|block| match block {
            AssistantContent::Text(text) => Some(text.text.as_str()),
            _ => None,
        })
        .collect()
}

/// The recorded reply's messages without their envelopes, as one unary reply message.
fn unary_reply() -> Vec<u8> {
    RESPONSE_HEX
        .lines()
        .take(2)
        .flat_map(|line| unhex(line)[5..].to_vec())
        .collect()
}

/// A unary call in the JSON encoding: the request is the field layout keyed by names, and the
/// reply is read by key paths.
#[tokio::test]
async fn a_unary_json_call_writes_and_reads_json() {
    let mut value = with_protocol("connect-unary");
    value["encoding"] = json!("json");
    value["response"] = json!({
        "text": "reply.text",
        "usage": { "input": "usage.input", "output": "usage.output" },
        "done": "done"
    });
    let reply =
        br#"{"reply":{"text":"Hello there."},"usage":{"input":12,"output":"3"},"done":true}"#;
    let (events, head, body) = round_trip(reply.to_vec(), value).await;
    assert_eq!(String::from_utf8(body).unwrap(), UNARY_JSON_GOLDEN.trim());
    let head = head.to_ascii_lowercase();
    assert!(head.contains("content-type: application/json"), "{head}");
    let message = final_message(&events);
    assert_eq!(
        (text_of(message), message.usage.input, message.usage.output),
        ("Hello there.".to_string(), 12, 3)
    );
}

/// A GET call carries its message base64url-encoded in the query, with no body and no protocol
/// header, and reads one bare reply message.
#[tokio::test]
async fn a_get_call_puts_its_message_in_the_query() {
    let (events, head, body) = round_trip(unary_reply(), with_protocol("connect-get")).await;
    let first_line = head.lines().next().unwrap().to_string();
    assert_eq!(
        (first_line, body.len()),
        (format!("GET {} HTTP/1.1", GET_TARGET_GOLDEN.trim()), 0)
    );
    assert!(
        !head
            .to_ascii_lowercase()
            .contains("connect-protocol-version"),
        "{head}"
    );
    assert_eq!(text_of(final_message(&events)), "Hello there.");
}

/// gRPC-Web sends the enveloped request with its own headers, reads data frames, and ends at
/// the trailers frame: status 0 settles the turn, any other fails it with the decoded message.
#[tokio::test]
async fn grpc_web_reads_frames_until_its_trailers() {
    let (events, head, body) = round_trip(
        unhex(GRPC_WEB_HEX.lines().next().unwrap()),
        with_protocol("grpc-web"),
    )
    .await;
    assert_eq!(hex::encode(body), REQUEST_GOLDEN_HEX.trim());
    let head = head.to_ascii_lowercase();
    for header in ["content-type: application/grpc-web+proto", "x-grpc-web: 1"] {
        assert!(head.contains(header), "{header} in {head}");
    }
    let ok = final_message(&events);
    assert_eq!(
        (ok.stop_reason, text_of(ok)),
        (StopReason::Stop, "Hello there.".to_string())
    );
    let (events, _, _) = round_trip(
        unhex(GRPC_WEB_HEX.lines().nth(1).unwrap()),
        with_protocol("grpc-web"),
    )
    .await;
    let failed = final_message(&events);
    assert_eq!(
        (failed.stop_reason, failed.error_message.clone()),
        (
            StopReason::Error,
            Some("gRPC-Web error: 8: quota spent".to_string())
        )
    );
}

/// Move complete chunks of a chunked request body from `raw` into `body`; `true` once the
/// terminating chunk arrived.
fn take_chunks(raw: &mut Vec<u8>, body: &mut Vec<u8>) -> bool {
    loop {
        let Some(line_end) = raw.windows(2).position(|pair| pair == b"\r\n") else {
            return false;
        };
        let size = usize::from_str_radix(std::str::from_utf8(&raw[..line_end]).unwrap(), 16)
            .expect("a chunk size");
        if size == 0 {
            return true;
        }
        if raw.len() < line_end + 2 + size + 2 {
            return false;
        }
        body.extend_from_slice(&raw[line_end + 2..line_end + 2 + size]);
        raw.drain(..line_end + 2 + size + 2);
    }
}

/// The next whole request frame, reading the socket as needed.
async fn next_frame(
    socket: &mut tokio::net::TcpStream,
    raw: &mut Vec<u8>,
    body: &mut Vec<u8>,
) -> Vec<u8> {
    let mut chunk = [0u8; 4096];
    loop {
        take_chunks(raw, body);
        if body.len() >= 5 {
            let len = u32::from_be_bytes([body[1], body[2], body[3], body[4]]) as usize;
            if body.len() >= 5 + len {
                return body.drain(..5 + len).collect();
            }
        }
        let read = socket.read(&mut chunk).await.unwrap();
        assert_ne!(read, 0, "the request body ended before its next frame");
        raw.extend_from_slice(&chunk[..read]);
    }
}

/// A full-duplex call over two turns of one session. The first turn sends the request and reads
/// a tool call up to its done marker, leaving the call open; the next turn sends the tool result
/// as a later frame on the same request body, reads the answer, and closes the call (the body's
/// terminating chunk arrives).
#[tokio::test]
async fn a_full_duplex_call_sends_the_tool_result_on_the_open_stream() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut raw = Vec::new();
        let mut chunk = [0u8; 4096];
        let head_end = loop {
            let read = socket.read(&mut chunk).await.unwrap();
            assert_ne!(read, 0, "the request ended before its headers");
            raw.extend_from_slice(&chunk[..read]);
            if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                break pos;
            }
        };
        let head = String::from_utf8_lossy(&raw[..head_end]).to_ascii_lowercase();
        raw.drain(..head_end + 4);
        let mut body = Vec::new();
        let first = next_frame(&mut socket, &mut raw, &mut body).await;
        let replies: Vec<Vec<u8>> = BIDI_REPLIES_HEX.lines().map(unhex).collect();
        socket
            .write_all(
                b"HTTP/1.1 200 OK\r\ncontent-type: application/connect+proto\r\nconnection: close\r\n\r\n",
            )
            .await
            .unwrap();
        socket.write_all(&replies[0]).await.unwrap();
        let second = next_frame(&mut socket, &mut raw, &mut body).await;
        socket.write_all(&replies[1]).await.unwrap();
        // The call closes once the turn settles: its request body ends.
        while !take_chunks(&mut raw, &mut body) {
            let read = socket.read(&mut chunk).await.unwrap();
            assert_ne!(
                read, 0,
                "the request body ended without its terminating chunk"
            );
            raw.extend_from_slice(&chunk[..read]);
        }
        (head, first, second)
    });
    let model = model(&format!("http://{addr}"), &with_protocol("connect-bidi"));
    let options = StreamOptions {
        api_key: Some("test-key".into()),
        max_tokens: Some(256),
        session_id: Some("session-bidi".into()),
        ..Default::default()
    };
    let mut context = context();
    let first = crate::stream(&model, &context, Some(options.clone()))
        .unwrap()
        .result()
        .await;
    let call = match first.content.as_slice() {
        [AssistantContent::ToolCall(call)] => call.clone(),
        other => panic!("the first turn ended on {other:?}"),
    };
    assert_eq!(
        (first.stop_reason, call.id.as_str(), call.name.as_str()),
        (StopReason::ToolUse, "call-1", "read")
    );
    context.messages.push(Message::Assistant(first));
    context
        .messages
        .push(Message::ToolResult(ToolResultMessage {
            tool_call_id: "call-1".into(),
            tool_name: "read".into(),
            content: vec![crate::types::UserOrToolContent::Text(TextContent {
                text: "file body".into(),
                text_signature: None,
                rest: Map::default(),
            })],
            details: None,
            is_error: false,
            timestamp: 3,
            rest: Map::default(),
        }));
    let second = crate::stream(&model, &context, Some(options))
        .unwrap()
        .result()
        .await;
    assert_eq!(
        (second.stop_reason, text_of(&second)),
        (StopReason::Stop, "Done.".to_string())
    );
    let (head, first_frame, second_frame) = server.await.unwrap();
    assert!(head.contains("transfer-encoding: chunked"), "{head}");
    assert_eq!(
        (hex::encode(first_frame), hex::encode(second_frame)),
        (
            REQUEST_GOLDEN_HEX.trim().to_string(),
            BIDI_FOLLOW_UP_HEX.trim().to_string()
        )
    );
}

/// Protocol load errors name the key.
#[test]
fn protocol_errors_name_the_key() {
    let refused = |mutate: &dyn Fn(&mut Value)| {
        let mut value = descriptor_value();
        mutate(&mut value);
        descriptor::parse(&value).unwrap_err()
    };
    assert_eq!(
        [
            refused(&|value| value["protocol"] = json!("grpc")),
            refused(&|value| {
                value["protocol"] = json!("connect-unary");
                value["streaming"] = json!(true);
            }),
            refused(&|value| {
                value["protocol"] = json!("grpc-web");
                value["encoding"] = json!("json");
            }),
            refused(&|value| {
                value["protocol"] = json!("connect-bidi");
                value["response"].as_object_mut().unwrap().remove("done");
            }),
            refused(&|value| value["followUp"] = json!({ "root": [] })),
        ],
        [
            "compat.connect.protocol: unknown protocol \"grpc\" (expected one of: connect-stream, connect-unary, connect-get, grpc-web, connect-bidi)".to_string(),
            "compat.connect.streaming: contradicts protocol \"connect-unary\"; leave it out".to_string(),
            "compat.connect.encoding: \"json\" is for the connect-unary and connect-get protocols".to_string(),
            "compat.connect.response.done: the connect-bidi protocol needs a done marker to end each turn".to_string(),
            "compat.connect.followUp: only the connect-bidi protocol sends later messages".to_string(),
        ]
    );
}
