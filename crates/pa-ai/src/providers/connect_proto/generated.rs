//! Values a request generates rather than reads: a random id, drawn from the request's own
//! random source, so a test that seeds that source sees the same ids every run; a stable id
//! derived from the session id; and the request's clock reading as ISO 8601 text.

use rand::RngCore;
use sha2::{Digest, Sha256};

/// The namespace a session id is hashed under for its stable UUID.
const SESSION_UUID_NAMESPACE: &str = "prime-agent.connect.session:";

/// A random RFC 4122 version 4 UUID, lowercase and hyphenated: 16 random bytes with the version
/// nibble set to 4 and the variant bits to `10`.
pub(crate) fn uuid_v4(rng: &mut dyn RngCore) -> String {
    let mut bytes = [0u8; 16];
    rng.fill_bytes(&mut bytes);
    v4_text(bytes)
}

/// `sessionUuid`: the session's stable conversation id, the same across turns and restarts with
/// nothing stored: the first 16 bytes of `sha256("prime-agent.connect.session:" + sessionId)`
/// with the version 4 and RFC 4122 variant bits set. `None` without a session id (or an empty
/// one).
pub(crate) fn session_uuid(session_id: Option<&str>) -> Option<String> {
    let session_id = session_id.filter(|id| !id.is_empty())?;
    let digest = Sha256::digest(format!("{SESSION_UUID_NAMESPACE}{session_id}"));
    let mut bytes = [0u8; 16];
    bytes.copy_from_slice(&digest[..16]);
    Some(v4_text(bytes))
}

/// The clock reading as UTC ISO 8601 text with millisecond precision
/// (`2025-12-06T05:46:40.123Z`).
pub(crate) fn iso8601(millis: u64) -> String {
    let seconds = millis / 1000;
    let days = seconds / 86_400;
    let of_day = seconds % 86_400;
    // Days since 1970-01-01 to a civil date (H. Hinnant's `civil_from_days`, for days >= 0).
    let shifted = days + 719_468;
    let era = shifted / 146_097;
    let of_era = shifted % 146_097;
    let year_of_era = (of_era - of_era / 1460 + of_era / 36_524 - of_era / 146_096) / 365;
    let of_year = of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let shifted_month = (5 * of_year + 2) / 153;
    let day = of_year - (153 * shifted_month + 2) / 5 + 1;
    let month = if shifted_month < 10 {
        shifted_month + 3
    } else {
        shifted_month - 9
    };
    let year = year_of_era + era * 400 + u64::from(month <= 2);
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}.{:03}Z",
        of_day / 3600,
        of_day / 60 % 60,
        of_day % 60,
        millis % 1000
    )
}

/// 16 bytes as a version 4 UUID: the version nibble set to 4 and the variant bits to `10`,
/// lowercase and hyphenated.
fn v4_text(mut bytes: [u8; 16]) -> String {
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    let hex = hex::encode(bytes);
    format!(
        "{}-{}-{}-{}-{}",
        &hex[0..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..32]
    )
}
