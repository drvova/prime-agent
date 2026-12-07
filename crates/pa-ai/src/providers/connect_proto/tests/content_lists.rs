//! A message's `images` and `blocks` lists.

use serde_json::{json, Value};

use super::{descriptor, request, strings};
use crate::providers::connect_proto::*;
use crate::types::Message;

const CONTENT_DESCRIPTOR: &str = include_str!("../fixtures/descriptor.content.json");
/// Computed by a standalone script from the plan's list definitions and the protobuf spec.
const CONTENT_GOLDEN_HEX: &str = include_str!("../fixtures/request.content.golden.hex");

fn content_value() -> Value {
    serde_json::from_str(CONTENT_DESCRIPTOR).expect("content descriptor")
}

/// A user turn with text and an image, an assistant turn with thinking, text and a tool call,
/// and a tool result with text and an image.
fn content_conversation() -> Vec<Message> {
    serde_json::from_value(json!([
        {"role": "user", "timestamp": 1, "content": [
            {"type": "text", "text": "Look:"},
            {"type": "image", "mimeType": "image/png", "data": "iVBORw0KGgo="}
        ]},
        {"role": "assistant", "api": API_CONNECT_PROTO, "provider": "example-connect",
         "model": "example-model", "usage": Usage::default(), "stopReason": "toolUse",
         "timestamp": 2,
         "content": [
            {"type": "thinking", "thinking": "Hmm."},
            {"type": "text", "text": "A logo."},
            {"type": "toolCall", "id": "call-1", "name": "ls", "arguments": {"path": "."}}
         ]},
        {"role": "toolResult", "toolCallId": "call-1", "toolName": "ls", "isError": false,
         "timestamp": 3, "content": [
            {"type": "text", "text": "a.txt"},
            {"type": "image", "mimeType": "image/jpeg", "data": "/9j/4A=="}
        ]}
    ]))
    .expect("conversation")
}

fn encode(value: &Value, messages: &[Message], rng: &mut dyn rand::RngCore) -> Vec<u8> {
    request::encode(
        &descriptor::parse(value)
            .expect("the content descriptor validates")
            .request,
        &request::RequestValues {
            model_id: "example-model",
            system_prompt: None,
            session_id: None,
            max_tokens: None,
            reasoning: None,
            messages,
            tools: &[],
            now_ms: 0,
            api_key: None,
            client_version: "0.0.0",
        },
        rng,
    )
    .unwrap()
}

/// Golden-body gate: each message's images (mime type, bytes, base64) and its blocks in order,
/// each with its kind and the fields that kind has; a tool result is one `toolResult` block and
/// then its images.
#[test]
fn images_and_blocks_encode_to_the_independent_golden() {
    let body = encode(
        &content_value(),
        &content_conversation(),
        &mut rand::thread_rng(),
    );
    assert_eq!(hex::encode(body), CONTENT_GOLDEN_HEX.trim());
}

/// `uuidPerItem` inside the lists: one id per image and per block, none repeated.
#[test]
fn uuid_per_item_draws_one_id_per_image_and_block() {
    let mut value = content_value();
    let fields = &mut value["request"]["root"][0]["fields"];
    for list in [1, 2] {
        fields[list]["fields"]
            .as_array_mut()
            .unwrap()
            .push(json!({ "name": "id", "field": 15, "type": "string", "from": "uuidPerItem" }));
    }
    let body = encode(&value, &content_conversation(), &mut rand::thread_rng());
    let ids = [strings(&body, &[1, 2, 15]), strings(&body, &[1, 3, 15])].concat();
    let distinct: std::collections::BTreeSet<&String> = ids.iter().collect();
    // Two images; three blocks of the user turn's two, the assistant's three, the result's two.
    assert_eq!((ids.len(), distinct.len()), (9, 9));
}

/// A list's sources are read in its own scope: a block source in an image is refused, naming
/// the scope and what it has.
#[test]
fn list_sources_are_scoped() {
    let mut value = content_value();
    value["request"]["root"][0]["fields"][1]["fields"][0]["from"] = json!("kind");
    assert_eq!(
        descriptor::parse(&value).unwrap_err(),
        "compat.connect.request.root[0].fields[1].fields[0].from: unknown source \"kind\" in the image scope (expected one of: mimeType, data, uuidPerItem)"
    );
}
