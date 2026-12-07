//! Protobuf field types past the first set: fixed-width, zigzag and floating-point scalars,
//! packed and unpacked repeated scalars, maps, `oneof` groups, and typed usage counts.

use serde_json::{json, Value};

use super::{descriptor, request, round_trip, second_conversation, unhex, wire};
use crate::providers::connect_proto::*;

const TYPES_DESCRIPTOR: &str = include_str!("../fixtures/descriptor.types.json");
/// Two bodies, computed by a standalone script from the protobuf encoding spec: with
/// `maxTokens` 256, then without it.
const TYPES_GOLDEN_HEX: &str = include_str!("../fixtures/request.types.golden.hex");
const TYPES_RESPONSE_HEX: &str = include_str!("../fixtures/response.types.hex");

fn types_value() -> Value {
    serde_json::from_str(TYPES_DESCRIPTOR).expect("types descriptor")
}

/// Golden-body gate: every scalar type, packed and unpacked repeated scalars, two maps and two
/// `oneof` groups, over a fixed conversation and clock. With `maxTokens` the `limit` group writes
/// `budget`; without it `budget` has no value and the group writes `unbounded`. The `target`
/// group skips `bySession` (no session) for `byModel` both times.
#[test]
fn the_typed_layout_encodes_to_the_independent_golden() {
    let descriptor = descriptor::parse(&types_value()).expect("the types descriptor validates");
    let messages = second_conversation();
    let body = |max_tokens: Option<u64>| {
        hex::encode(
            request::encode(
                &descriptor.request,
                &request::RequestValues {
                    model_id: "example-model",
                    system_prompt: None,
                    session_id: None,
                    max_tokens,
                    reasoning: None,
                    messages: &messages,
                    tools: &[],
                    now_ms: 1_765_000_000_123,
                    api_key: None,
                    client_version: "0.0.0",
                },
                &mut rand::thread_rng(),
            )
            .unwrap(),
        )
    };
    assert_eq!(
        [body(Some(256)), body(None)],
        TYPES_GOLDEN_HEX
            .lines()
            .map(str::to_string)
            .collect::<Vec<_>>()[..]
    );
}

#[test]
fn zigzag_maps_signed_values_as_the_protobuf_spec_lists() {
    let cases = [
        (0, 0),
        (-1, 1),
        (1, 2),
        (-2, 3),
        (2_147_483_647, 4_294_967_294),
        (-2_147_483_648, 4_294_967_295),
        (i64::MAX, u64::MAX - 1),
        (i64::MIN, u64::MAX),
    ];
    for (signed, mapped) in cases {
        assert_eq!(
            (wire::zigzag(signed), wire::unzigzag(mapped)),
            (mapped, signed)
        );
    }
}

/// Typed usage counts read their own wire type: a fixed32 input, and an output written as a
/// packed run of sint64 values (the last one counts).
#[tokio::test]
async fn typed_usage_counts_read_fixed_and_packed_values() {
    let (events, _, _) = round_trip(unhex(TYPES_RESPONSE_HEX), types_value()).await;
    let message = super::final_message(&events);
    assert_eq!(
        (
            message.stop_reason,
            message.usage.input,
            message.usage.output,
            message.usage.total_tokens
        ),
        (StopReason::Stop, 12, 7, 19)
    );
}

/// The new types' load errors name the field: a `oneof` member after one that always has a
/// value, a repeated field in a `oneof`, `packed` on strings, a constant out of its type's range,
/// a float map key, and an unknown type's list.
#[test]
fn field_type_errors_name_the_field() {
    let refused = |index: usize, field: Value| {
        let mut value = types_value();
        value["request"]["root"][index] = field;
        descriptor::parse(&value).unwrap_err()
    };
    assert_eq!(
        [
            refused(14, json!({ "name": "bySession", "field": 15, "type": "string", "value": "s", "oneof": "target" })),
            refused(17, json!({ "name": "unbounded", "field": 18, "type": "repeated bool", "value": [true], "oneof": "limit" })),
            refused(0, json!({ "name": "stops", "field": 1, "type": "repeated string", "value": ["a"], "packed": true })),
            refused(4, json!({ "name": "offset", "field": 5, "type": "sfixed32", "value": 3_000_000_000_u64 })),
            refused(12, json!({ "name": "labels", "field": 13, "type": "map<float,string>", "value": {} })),
            refused(0, json!({ "name": "t", "field": 1, "type": "int32", "value": 1 })),
        ],
        [
            "compat.connect.request.root[15]: oneof \"target\" could never set this field: \"bySession\" before it always has a value".to_string(),
            "compat.connect.request.root[17].oneof: a repeated or map field cannot be in a oneof".to_string(),
            "compat.connect.request.root[0].packed: a repeated string field cannot be packed (only numbers and bools are)".to_string(),
            "compat.connect.request.root[4].value: does not fit type \"sfixed32\"".to_string(),
            "compat.connect.request.root[12].type: a map key is a string, bool or integer type, not \"float\"".to_string(),
            "compat.connect.request.root[0].type: unknown type \"int32\" (expected one of: string, bytes, bool, varint, message, repeated message, json, fixed32, fixed64, sfixed32, sfixed64, sint32, sint64, float, double, repeated <scalar>, map<key,value>)".to_string(),
        ]
    );
}
