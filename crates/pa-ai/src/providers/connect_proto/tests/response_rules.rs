//! The response side: error and stop reason paths, text split over paths, and response headers
//! and end-of-stream trailers read by name.

use serde_json::{json, Value};

use super::{descriptor, descriptor_value, final_message, round_trip_with_head, unhex};
use crate::providers::connect_proto::frame::{self, FLAG_END_STREAM};
use crate::providers::connect_proto::*;

/// Three reply streams computed by a standalone script from the plan and the Connect envelope:
/// (A) text over two paths, a mapped stop reason and trailer usage; (B) an error inside a frame;
/// (C) an unmapped stop reason.
const RULES_HEX: &str = include_str!("../fixtures/response.rules.hex");

fn rules_value() -> Value {
    let mut value = descriptor_value();
    value["response"] = json!({
        "text": ["1.2", "1.3"],
        "usage": { "input": "3.1", "output": "3.2" },
        "done": "4",
        "errorMessage": "5.1",
        "errorCode": "5.2",
        "stopReason": { "path": "6", "map": { "1": "stop", "2": "length", "3": "toolUse", "4": "error" } },
        "headers": { "errorMessage": "X-Error-Message", "usage": { "input": "x-input-tokens" } },
        "trailers": { "errorCode": "error-code", "usage": { "output": "output-tokens" } }
    });
    value
}

fn stream(index: usize) -> Vec<u8> {
    unhex(RULES_HEX.lines().nth(index).unwrap())
}

/// Outcome of one stream: its stop reason, raw stop reason, error, text and usage.
async fn outcome(
    head: &'static str,
    response: Vec<u8>,
) -> (StopReason, Option<String>, Option<String>, String, u64, u64) {
    let (events, _, _) = round_trip_with_head(head, response, rules_value()).await;
    let message = final_message(&events);
    let text = message
        .content
        .iter()
        .filter_map(|block| match block {
            AssistantContent::Text(text) => Some(text.text.as_str()),
            _ => None,
        })
        .collect();
    (
        message.stop_reason,
        message.stop_reason_raw.clone(),
        message.error_message.clone(),
        text,
        message.usage.input,
        message.usage.output,
    )
}

/// Text split over two paths joins in order; the mapped stop reason (`2` → length) settles the
/// turn and is reported raw; the input count comes from a response header and the output count
/// from the end-of-stream trailer's metadata.
#[tokio::test]
async fn split_text_a_mapped_stop_and_header_and_trailer_usage() {
    assert_eq!(
        outcome("x-input-tokens: 5\r\n", stream(0)).await,
        (
            StopReason::Length,
            Some("2".to_string()),
            None,
            "Hello there".to_string(),
            5,
            9
        )
    );
}

/// An unmapped stop reason is reported as-is and leaves the stop reason alone.
#[tokio::test]
async fn an_unmapped_stop_reason_is_reported_raw() {
    assert_eq!(
        outcome("", stream(2)).await,
        (
            StopReason::Stop,
            Some("7".to_string()),
            None,
            "ok".to_string(),
            0,
            0
        )
    );
}

/// An error read in an ordinary frame, a response header, or a trailer ends the stream with it.
#[tokio::test]
async fn errors_read_from_a_frame_a_header_or_a_trailer_fail_the_turn() {
    let mut trailer_error = unhex(RULES_HEX.lines().nth(2).unwrap());
    // Replace the clean trailer with one whose metadata carries the error code.
    trailer_error.truncate(trailer_error.len() - 7);
    trailer_error.extend(frame::encode(
        FLAG_END_STREAM,
        br#"{"metadata":{"error-code":["denied"]}}"#,
    ));
    let mut errors = Vec::new();
    for (head, response) in [
        ("", stream(1)),
        ("x-error-message: overloaded\r\n", stream(0)),
        ("", trailer_error),
    ] {
        let (stop, _, error, _, _, _) = outcome(head, response).await;
        errors.push((stop, error));
    }
    assert_eq!(
        errors,
        [
            "Connect response error: resource_exhausted: quota spent",
            "Connect response error: overloaded",
            "Connect response error: denied",
        ]
        .map(|error| (StopReason::Error, Some(error.to_string())))
    );
}

/// A stop reason mapped to an unknown agent reason is refused at load, naming the wire value.
#[test]
fn an_unknown_stop_reason_is_refused() {
    let mut value = rules_value();
    value["response"]["stopReason"]["map"]["9"] = json!("halt");
    assert_eq!(
        descriptor::parse(&value).unwrap_err(),
        "compat.connect.response.stopReason.map.9: unknown stop reason \"halt\" (expected one of: stop, length, toolUse, error)"
    );
}
