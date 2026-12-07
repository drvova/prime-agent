//! `dynamicHeaders` values: each template's placeholders filled from one request's values, some
//! read (the session id, the client version, the model id) and some derived (a digest of the API
//! key, a random id, the session's stable UUID, the request's clock reading in four forms). The placeholders are a closed
//! set, checked at load by the descriptor.

use std::cell::OnceCell;

use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use base64::Engine;
use hmac::{Hmac, Mac};
use rand::RngCore;
use sha2::{Digest, Sha256};

use super::generated::{iso8601, session_uuid, uuid_v4};

/// The prefix of a salted key digest placeholder, `{{sha256ApiKey:<salt>}}`.
pub(crate) const SALTED_KEY_DIGEST: &str = "{{sha256ApiKey:";

/// The prefixes of the signing placeholders: `{{sha256:<parts>}}` (unkeyed) and
/// `{{hmacSha256:<parts>}}` (keyed by the API key), each optionally ending `:base64`.
pub(crate) const SIGNATURES: [&str; 2] = ["{{sha256:", "{{hmacSha256:"];

/// A part a signature covers.
#[derive(Clone, Copy)]
enum Part {
    Method,
    Path,
    Query,
    Body,
    TimestampSeconds,
    TimestampMillis,
    SessionId,
}

/// The parts a signature may cover by name, joined with `\n` in the order written.
const SIGNED_PARTS: &[(&str, Part)] = &[
    ("method", Part::Method),
    ("path", Part::Path),
    ("query", Part::Query),
    ("body", Part::Body),
    ("timestampSeconds", Part::TimestampSeconds),
    ("timestampMillis", Part::TimestampMillis),
    ("sessionId", Part::SessionId),
];

/// The request a signature covers: its method, URL path and query (without `?`), and the
/// exact bytes of its HTTP body (a Connect envelope included).
pub(crate) struct Signing<'a> {
    pub method: &'a str,
    pub path: &'a str,
    pub query: &'a str,
    pub body: &'a [u8],
}

/// A signing placeholder read: keyed or not, its parts, and whether it is written as base64.
struct Signature {
    keyed: bool,
    parts: Vec<Part>,
    base64: bool,
}

/// Read a signing placeholder: `None` for any other placeholder, an error naming the problem for
/// a signature over no parts or an unknown one.
pub(crate) fn check_signature(placeholder: &str) -> Option<Result<(), String>> {
    signature(placeholder).map(|signature| signature.map(drop))
}

fn signature(placeholder: &str) -> Option<Result<Signature, String>> {
    let (keyed, rest) = SIGNATURES
        .iter()
        .zip([false, true])
        .find_map(|(prefix, keyed)| {
            placeholder
                .strip_prefix(prefix)
                .and_then(|rest| rest.strip_suffix("}}"))
                .map(|rest| (keyed, rest))
        })?;
    let (rest, base64) = rest
        .strip_suffix(":base64")
        .map_or((rest, false), |rest| (rest, true));
    let mut parts = Vec::new();
    for name in rest.split(',') {
        let Some(&(_, part)) = SIGNED_PARTS.iter().find(|(known, _)| *known == name) else {
            return Some(Err(format!(
                "placeholder {placeholder} signs an unknown part \"{name}\" (expected parts joined by ',' from: {}, then an optional \":base64\")",
                SIGNED_PARTS
                    .iter()
                    .map(|(known, _)| *known)
                    .collect::<Vec<_>>()
                    .join(", ")
            )));
        };
        parts.push(part);
    }
    Some(Ok(Signature {
        keyed,
        parts,
        base64,
    }))
}

/// A signature's value on this request: `None` when the request is not signable here, a part has
/// no value (no session id), or a keyed signature has no API key.
fn sign(signature: &Signature, values: &HeaderValues<'_>) -> Option<String> {
    let signing = values.signing?;
    let mut message: Vec<u8> = Vec::new();
    for (index, part) in signature.parts.iter().enumerate() {
        if index > 0 {
            message.push(b'\n');
        }
        let seconds;
        let millis;
        let bytes: &[u8] = match part {
            Part::Method => signing.method.as_bytes(),
            Part::Path => signing.path.as_bytes(),
            Part::Query => signing.query.as_bytes(),
            Part::Body => signing.body,
            Part::TimestampSeconds => {
                seconds = (values.now_ms / 1000).to_string();
                seconds.as_bytes()
            }
            Part::TimestampMillis => {
                millis = values.now_ms.to_string();
                millis.as_bytes()
            }
            Part::SessionId => values.session_id?.as_bytes(),
        };
        message.extend_from_slice(bytes);
    }
    let digest: Vec<u8> = if signature.keyed {
        let mut mac = Hmac::<Sha256>::new_from_slice(values.api_key?.as_bytes())
            .expect("HMAC takes a key of any length");
        mac.update(&message);
        mac.finalize().into_bytes().to_vec()
    } else {
        Sha256::digest(&message).to_vec()
    };
    Some(if signature.base64 {
        STANDARD.encode(digest)
    } else {
        hex::encode(digest)
    })
}

/// One request's values for its dynamic headers.
pub(crate) struct HeaderValues<'a> {
    pub session_id: Option<&'a str>,
    pub client_version: &'a str,
    pub model_id: &'a str,
    /// The request's API key; `None` leaves out every header that digests it.
    pub api_key: Option<&'a str>,
    /// The request's one clock reading, in unix milliseconds.
    pub now_ms: u64,
    /// The request a signature covers; `None` (a body template) leaves signatures out.
    pub signing: Option<&'a Signing<'a>>,
}

/// Fill `template`'s placeholders. `{{uuid}}` reads `uuid`, drawn from `rng` the first time any
/// header of the request asks for it, so every `{{uuid}}` of one request is the same id. Empty
/// when a placeholder has no value on this request (no session id, no API key): the caller then
/// leaves the header out rather than send an empty value.
pub(crate) fn fill_template(
    template: &str,
    values: &HeaderValues<'_>,
    uuid: &OnceCell<String>,
    rng: &mut dyn RngCore,
) -> String {
    let mut out = String::with_capacity(template.len());
    let mut rest = template;
    while let Some(start) = rest.find("{{") {
        // The descriptor's check closed every "{{" and allowed only known placeholders.
        let Some(end) = rest[start..].find("}}").map(|end| start + end + 2) else {
            break;
        };
        out.push_str(&rest[..start]);
        let placeholder = &rest[start..end];
        let filled = match placeholder {
            signed if signature(signed).is_some() => signature(signed)
                .and_then(Result::ok)
                .and_then(|signature| sign(&signature, values)),
            "{{sessionId}}" => values.session_id.map(str::to_string),
            "{{clientVersion}}" => Some(values.client_version.to_string()),
            "{{modelId}}" => Some(values.model_id.to_string()),
            "{{uuid}}" => Some(uuid.get_or_init(|| uuid_v4(rng)).clone()),
            "{{timestampSeconds}}" => Some((values.now_ms / 1000).to_string()),
            "{{timestampMillis}}" => Some(values.now_ms.to_string()),
            "{{timestampIso8601}}" => Some(iso8601(values.now_ms)),
            "{{sessionUuid}}" => session_uuid(values.session_id),
            "{{checksumScramble}}" => Some(scramble(values.now_ms)),
            "{{sha256ApiKey}}" => values.api_key.map(|key| sha256_hex(key, "")),
            salted => salted
                .strip_prefix(SALTED_KEY_DIGEST)
                .and_then(|salt| salt.strip_suffix("}}"))
                .and_then(|salt| values.api_key.map(|key| sha256_hex(key, salt))),
        };
        let Some(filled) = filled else {
            return String::new();
        };
        out.push_str(&filled);
        rest = &rest[end..];
    }
    out.push_str(rest);
    out
}

/// Lowercase hex SHA-256 of the key with `salt` appended as text.
fn sha256_hex(key: &str, salt: &str) -> String {
    hex::encode(Sha256::digest(format!("{key}{salt}")))
}

/// `{{checksumScramble}}`: the clock reading in units of 1,000 seconds, its low six bytes
/// (big-endian) chained through `b[i] = ((b[i] ^ t) + i) & 0xff; t = b[i]` from `t = 165`, then
/// written as unpadded base64url.
pub(crate) fn scramble(millis: u64) -> String {
    let mut bytes = [0u8; 6];
    bytes.copy_from_slice(&(millis / 1_000_000).to_be_bytes()[2..]);
    let mut previous: u8 = 165;
    for (index, byte) in (0u8..).zip(bytes.iter_mut()) {
        *byte = (*byte ^ previous).wrapping_add(index);
        previous = *byte;
    }
    URL_SAFE_NO_PAD.encode(bytes)
}
