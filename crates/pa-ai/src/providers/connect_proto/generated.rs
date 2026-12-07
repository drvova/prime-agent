//! Values a request generates rather than reads: a random id, drawn from the request's own
//! random source, so a test that seeds that source sees the same ids every run.

use rand::RngCore;

/// A random RFC 4122 version 4 UUID, lowercase and hyphenated: 16 random bytes with the version
/// nibble set to 4 and the variant bits to `10`.
pub(crate) fn uuid_v4(rng: &mut dyn RngCore) -> String {
    let mut bytes = [0u8; 16];
    rng.fill_bytes(&mut bytes);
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
