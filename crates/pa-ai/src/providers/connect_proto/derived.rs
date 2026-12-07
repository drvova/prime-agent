//! `dynamicHeaders` values: each template's placeholders filled from one request's values, some
//! read (the session id, the client version, the model id) and some derived (a digest of the API
//! key, a random id, the session's stable UUID, the request's clock reading in four forms). The placeholders are a closed
//! set, checked at load by the descriptor.

use std::cell::OnceCell;

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use rand::RngCore;
use sha2::{Digest, Sha256};

use super::generated::{iso8601, session_uuid, uuid_v4};

/// The prefix of a salted key digest placeholder, `{{sha256ApiKey:<salt>}}`.
pub(crate) const SALTED_KEY_DIGEST: &str = "{{sha256ApiKey:";

/// One request's values for its dynamic headers.
pub(crate) struct HeaderValues<'a> {
    pub session_id: Option<&'a str>,
    pub client_version: &'a str,
    pub model_id: &'a str,
    /// The request's API key; `None` leaves out every header that digests it.
    pub api_key: Option<&'a str>,
    /// The request's one clock reading, in unix milliseconds.
    pub now_ms: u64,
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
