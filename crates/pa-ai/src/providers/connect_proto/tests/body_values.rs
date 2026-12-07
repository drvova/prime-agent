//! Body values: `default`, `template`, the clock formats and the session's stable UUID, in the
//! body and in the headers.

use serde_json::{json, Value};

use super::{descriptor, model, request, second_conversation};
use crate::providers::connect_proto::generated::{iso8601, session_uuid};
use crate::providers::connect_proto::*;

const VALUES_DESCRIPTOR: &str = include_str!("../fixtures/descriptor.values.json");
/// Computed by a standalone script from the plan's definitions and the protobuf encoding spec.
const VALUES_GOLDEN_HEX: &str = include_str!("../fixtures/request.values.golden.hex");
const NOW_MS: u64 = 1_765_000_000_123;

fn values_value() -> Value {
    serde_json::from_str(VALUES_DESCRIPTOR).expect("values descriptor")
}

/// Golden-body gate: the clock formats and the session UUID read one instant and one session
/// id; a template substitutes request sources, a header-only key digest and its item's sources;
/// a source with no value (no system prompt, no `maxTokens`, no thinking) writes its `default`.
#[test]
fn body_values_encode_to_the_independent_golden() {
    let descriptor = descriptor::parse(&values_value()).expect("the values descriptor validates");
    let messages = second_conversation();
    let body = request::encode(
        &descriptor.request,
        &request::RequestValues {
            model_id: "example-model",
            system_prompt: None,
            session_id: Some("session-123"),
            max_tokens: None,
            reasoning: None,
            messages: &messages,
            tools: &[],
            now_ms: NOW_MS,
            api_key: Some("test-key"),
            client_version: "0.0.0",
        },
        &mut rand::thread_rng(),
    )
    .unwrap();
    assert_eq!(hex::encode(body), VALUES_GOLDEN_HEX.trim());
}

/// ISO 8601 and the session UUID against vectors computed outside this code; an absent or empty
/// session id has no UUID.
#[test]
fn clock_text_and_session_uuid_match_independent_vectors() {
    assert_eq!(
        [
            0,
            951_782_400_000,
            NOW_MS,
            4_102_444_799_999,
            253_402_300_799_999
        ]
        .map(iso8601),
        [
            "1970-01-01T00:00:00.000Z",
            "2000-02-29T00:00:00.000Z",
            "2025-12-06T05:46:40.123Z",
            "2099-12-31T23:59:59.999Z",
            "9999-12-31T23:59:59.999Z",
        ]
        .map(String::from)
    );
    assert_eq!(
        [Some("session-123"), Some("a"), Some(""), None].map(session_uuid),
        [
            Some("8aa1428d-d556-46b3-9b49-10014b84b3e8".to_string()),
            Some("83bb9d23-8333-4eee-a661-019dd642e421".to_string()),
            None,
            None,
        ]
    );
}

/// The headers' new placeholders read the same instant and session; without a session the
/// session UUID header is left out.
#[test]
fn header_clock_formats_and_session_uuid_fill() {
    let descriptor = descriptor::parse(&values_value()).unwrap();
    let model = model("http://unused", &values_value());
    let dynamic = |session_id: Option<&str>| {
        request_headers(
            &model,
            &descriptor,
            &StreamOptions {
                session_id: session_id.map(str::to_string),
                ..Default::default()
            },
            "test-key",
            NOW_MS,
            &super::UNSIGNED,
            &mut rand::thread_rng(),
        )
        .into_iter()
        .filter(|(name, _)| name.starts_with("x-"))
        .collect::<Vec<_>>()
    };
    let pairs = |items: &[(&str, &str)]| {
        items
            .iter()
            .map(|(name, value)| ((*name).to_string(), (*value).to_string()))
            .collect::<Vec<_>>()
    };
    assert_eq!(
        dynamic(Some("session-123")),
        pairs(&[
            ("x-conversation", "8aa1428d-d556-46b3-9b49-10014b84b3e8"),
            ("x-sent-iso", "2025-12-06T05:46:40.123Z"),
            ("x-sent-ms", "1765000000123"),
        ])
    );
    assert_eq!(
        dynamic(None),
        pairs(&[
            ("x-sent-iso", "2025-12-06T05:46:40.123Z"),
            ("x-sent-ms", "1765000000123"),
        ])
    );
}

/// Load errors name the field: a default that does not fit, a default on a constant, a
/// template on a varint field, and a template placeholder outside the closed set (listing what
/// the field's scope can use).
#[test]
fn body_value_errors_name_the_field() {
    let refused = |field: Value| {
        let mut value = values_value();
        value["request"]["root"][0] = field;
        descriptor::parse(&value).unwrap_err()
    };
    assert_eq!(
        [
            refused(json!({ "name": "c", "field": 1, "type": "varint", "from": "maxTokens", "default": "x" })),
            refused(json!({ "name": "c", "field": 1, "type": "string", "value": "a", "default": "b" })),
            refused(json!({ "name": "c", "field": 1, "type": "varint", "template": "{{modelId}}" })),
            refused(json!({ "name": "c", "field": 1, "type": "string", "template": "{{role}}" })),
        ],
        [
            "compat.connect.request.root[0].default: does not fit type \"varint\"".to_string(),
            "compat.connect.request.root[0].default: only a \"from\" or \"template\" field has a default".to_string(),
            "compat.connect.request.root[0].template: only a string field is filled from a template".to_string(),
            "compat.connect.request.root[0].template: unknown placeholder {{role}} (expected one of: modelId, systemPrompt, sessionId, maxTokens, reasoning, uuid, timestampMillis, timestampSeconds, timestampIso8601, sessionUuid, clientVersion, sha256ApiKey, checksumScramble, sha256ApiKey:<salt>)".to_string(),
        ]
    );
}
