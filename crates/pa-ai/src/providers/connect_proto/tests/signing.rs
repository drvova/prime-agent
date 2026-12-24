//! Request signing (`{{sha256:<parts>}}`, `{{hmacSha256:<parts>}}`) and the descriptor's `auth`
//! block.

use serde_json::{json, Value};

use super::{
    descriptor, descriptor_value, model, round_trip, unhex, REQUEST_GOLDEN_HEX, RESPONSE_HEX,
};
use crate::providers::connect_proto::derived::Signing;
use crate::providers::connect_proto::*;

const NOW_MS: u64 = 1_765_000_000_123;

fn signed_value() -> Value {
    let mut value = descriptor_value();
    value["dynamicHeaders"] = json!({
        "x-body-sha256": "{{sha256:body}}",
        "x-signature": "{{hmacSha256:method,path,timestampMillis,body}}",
        "x-signature-b64": "{{hmacSha256:method,path,query,timestampSeconds,sessionId:base64}}"
    });
    value
}

fn signed_headers(value: &Value, api_key: &str, session_id: Option<&str>) -> Vec<(String, String)> {
    let descriptor = descriptor::parse(value).unwrap();
    let body = unhex(REQUEST_GOLDEN_HEX);
    request_headers(
        &model("http://unused", value),
        &descriptor,
        &StreamOptions {
            session_id: session_id.map(str::to_string),
            ..Default::default()
        },
        api_key,
        NOW_MS,
        &Signing {
            method: "POST",
            path: "/example.chat.v1.ChatService/StreamChat",
            query: "",
            body: &body,
        },
        &mut rand::thread_rng(),
    )
}

fn named<'a>(headers: &'a [(String, String)], prefix: &str) -> Vec<(&'a str, &'a str)> {
    headers
        .iter()
        .filter(|(name, _)| name.starts_with(prefix))
        .map(|(name, value)| (name.as_str(), value.as_str()))
        .collect()
}

/// Signatures over the recorded request body against values computed outside this code: the
/// unkeyed digest of the body, and HMACs keyed by the API key over parts joined with `\n`, in hex
/// and base64. A signature over a part with no value (no session id) or keyed with no key is left
/// out.
#[test]
fn signatures_match_independently_computed_values() {
    let value = signed_value();
    assert_eq!(
        named(
            &signed_headers(&value, "test-key", Some("session-123")),
            "x-"
        ),
        [
            ("x-client-name", "prime-agent"),
            (
                "x-body-sha256",
                "e6228f45020a53ae423ccf8e974d3251ed8c032443e58dda00de7a19a3f5349a"
            ),
            (
                "x-signature",
                "3bd1e7a6e23762cc49d89bd2991d34f8e030f42555c392b7f505ed32a4fb352c"
            ),
            (
                "x-signature-b64",
                "TGjdfveryDH93kd+JI4nMifrzS/qNQRE2oEg1//aOtc="
            ),
        ]
    );
    let unsigned = signed_headers(&value, "", None);
    let without: Vec<&str> = named(&unsigned, "x-")
        .into_iter()
        .map(|(name, _)| name)
        .collect();
    assert_eq!(without, ["x-client-name", "x-body-sha256"]);
}

/// The `auth` block names the key's header and scheme, or sends none; without one the key is a
/// bearer `authorization`.
#[test]
fn the_auth_block_places_the_key() {
    let auth = |block: Option<Value>| {
        let mut value = descriptor_value();
        if let Some(block) = block {
            value["auth"] = block;
        }
        signed_headers(&value, "test-key", None)
            .into_iter()
            .filter(|(name, _)| matches!(name.as_str(), "authorization" | "x-api-key"))
            .collect::<Vec<_>>()
    };
    let pair = |name: &str, value: &str| vec![(name.to_string(), value.to_string())];
    assert_eq!(
        [
            auth(None),
            auth(Some(json!({ "header": "x-api-key" }))),
            auth(Some(
                json!({ "header": "authorization", "scheme": "Token" })
            )),
            auth(Some(json!({ "none": true }))),
        ],
        [
            pair("authorization", "Bearer test-key"),
            pair("x-api-key", "test-key"),
            pair("authorization", "Token test-key"),
            Vec::new(),
        ]
    );
}

/// The headers sign the body as sent: through the stream entry, the signature a stub receives is
/// the body digest of the bytes it received.
#[tokio::test]
async fn the_sent_body_is_the_signed_body() {
    let (_, head, body) = round_trip(unhex(RESPONSE_HEX), signed_value()).await;
    let digest = hex::encode(<sha2::Sha256 as sha2::Digest>::digest(&body));
    assert!(
        head.to_ascii_lowercase()
            .contains(&format!("x-body-sha256: {digest}")),
        "{head}"
    );
}

/// Load errors: a signature over an unknown part, and an `auth` block that mixes `none` with a
/// header.
#[test]
fn signing_and_auth_errors_name_the_key() {
    let mut value = signed_value();
    value["dynamicHeaders"]["x-signature"] = json!("{{hmacSha256:method,url}}");
    let mut mixed = descriptor_value();
    mixed["auth"] = json!({ "none": true, "header": "x-api-key" });
    assert_eq!(
        [
            descriptor::parse(&value).unwrap_err(),
            descriptor::parse(&mixed).unwrap_err(),
        ],
        [
            "compat.connect.dynamicHeaders.x-signature: placeholder {{hmacSha256:method,url}} signs an unknown part \"url\" (expected parts joined by ',' from: method, path, query, body, timestampSeconds, timestampMillis, sessionId, then an optional \":base64\")".to_string(),
            "compat.connect.auth: give \"header\" (and an optional \"scheme\"), or \"none\": true alone".to_string(),
        ]
    );
}
