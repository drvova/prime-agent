//! The Connect protocol's envelope: every message of a streaming call is one frame, a 5-byte
//! prefix (`flags: u8`, then the payload length as a big-endian `u32`) and the payload. Flag
//! `0x01` marks a compressed payload; flag `0x02` marks the end-of-stream frame, whose payload is
//! a JSON object carrying the call's error (if any) and its trailers.

use std::collections::HashMap;
use std::io::{Read, Write};

use serde_json::Value;

/// The payload is compressed with the call's negotiated encoding.
pub(crate) const FLAG_COMPRESSED: u8 = 0x01;
/// The end-of-stream frame: a JSON trailer, never a message.
pub(crate) const FLAG_END_STREAM: u8 = 0x02;
/// gRPC-Web's trailers frame: HTTP/1-style `name: value` lines, never a message.
pub(crate) const FLAG_GRPC_TRAILERS: u8 = 0x80;
/// The largest payload a response frame may declare: a guard against reading a corrupt prefix
/// as a request to buffer gigabytes.
pub(crate) const MAX_FRAME_BYTES: usize = 32 << 20;

/// One decoded frame.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Frame {
    pub flags: u8,
    pub payload: Vec<u8>,
}

impl Frame {
    pub(crate) fn is_end_stream(&self) -> bool {
        self.flags & FLAG_END_STREAM != 0
    }

    pub(crate) fn is_compressed(&self) -> bool {
        self.flags & FLAG_COMPRESSED != 0
    }

    pub(crate) fn is_grpc_trailers(&self) -> bool {
        self.flags & FLAG_GRPC_TRAILERS != 0
    }
}

/// Encode one frame.
///
/// # Panics
///
/// Never in practice: a payload over 4 GiB cannot be framed and is a caller bug.
pub(crate) fn encode(flags: u8, payload: &[u8]) -> Vec<u8> {
    let len = u32::try_from(payload.len()).expect("a Connect frame payload fits in u32");
    let mut out = Vec::with_capacity(5 + payload.len());
    out.push(flags);
    out.extend_from_slice(&len.to_be_bytes());
    out.extend_from_slice(payload);
    out
}

/// Incremental frame decoder over a response body that arrives in arbitrary chunks.
#[derive(Debug)]
pub(crate) struct FrameDecoder {
    buffer: Vec<u8>,
    /// The flag bits the protocol defines.
    allowed: u8,
}

impl Default for FrameDecoder {
    /// A Connect stream's decoder: compressed and end-of-stream flags.
    fn default() -> Self {
        Self {
            buffer: Vec::new(),
            allowed: FLAG_COMPRESSED | FLAG_END_STREAM,
        }
    }
}

impl FrameDecoder {
    /// A gRPC-Web stream's decoder: compressed and trailers flags.
    pub(crate) fn grpc_web() -> Self {
        Self {
            buffer: Vec::new(),
            allowed: FLAG_COMPRESSED | FLAG_GRPC_TRAILERS,
        }
    }

    pub(crate) fn push(&mut self, bytes: &[u8]) {
        self.buffer.extend_from_slice(bytes);
    }

    /// The next complete frame, or `None` until more bytes arrive.
    ///
    /// # Errors
    ///
    /// A prefix with flag bits Connect does not define, or one declaring a payload over
    /// [`MAX_FRAME_BYTES`].
    pub(crate) fn next_frame(&mut self) -> Result<Option<Frame>, String> {
        let Some(prefix) = self.buffer.get(..5) else {
            return Ok(None);
        };
        let flags = prefix[0];
        if flags & !self.allowed != 0 {
            return Err(format!("Connect frame has unknown flag bits 0x{flags:02x}"));
        }
        let len = u32::from_be_bytes([prefix[1], prefix[2], prefix[3], prefix[4]]) as usize;
        if len > MAX_FRAME_BYTES {
            return Err(format!(
                "Connect frame declares {len} bytes, over the {MAX_FRAME_BYTES}-byte limit"
            ));
        }
        if self.buffer.len() < 5 + len {
            return Ok(None);
        }
        let payload = self.buffer[5..5 + len].to_vec();
        self.buffer.drain(..5 + len);
        Ok(Some(Frame { flags, payload }))
    }

    /// Bytes buffered that do not yet form a frame (non-zero at end of body: a truncated frame).
    pub(crate) fn pending(&self) -> usize {
        self.buffer.len()
    }
}

/// A payload gzip-compressed, as a compressed frame (or a unary body) carries it.
///
/// # Panics
///
/// Never: writing to an in-memory buffer cannot fail.
pub(crate) fn gzip(payload: &[u8]) -> Vec<u8> {
    let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
    encoder
        .write_all(payload)
        .expect("compressing into memory cannot fail");
    encoder
        .finish()
        .expect("compressing into memory cannot fail")
}

/// A compressed frame's payload, decompressed.
///
/// # Errors
///
/// A payload that is not gzip, or one that decompresses past [`MAX_FRAME_BYTES`].
pub(crate) fn gunzip(payload: &[u8]) -> Result<Vec<u8>, String> {
    let mut out = Vec::new();
    flate2::read::GzDecoder::new(payload)
        .take(MAX_FRAME_BYTES as u64 + 1)
        .read_to_end(&mut out)
        .map_err(|error| format!("Connect frame's gzip payload does not decompress: {error}"))?;
    if out.len() > MAX_FRAME_BYTES {
        return Err(format!(
            "Connect frame's gzip payload decompresses past the {MAX_FRAME_BYTES}-byte limit"
        ));
    }
    Ok(out)
}

/// The error an end-of-stream trailer reports, as `"<code>: <message>"`; `None` for a clean end.
///
/// # Errors
///
/// A trailer payload that is not a JSON object.
pub(crate) fn trailer_error(payload: &[u8]) -> Result<Option<String>, String> {
    if payload.is_empty() {
        return Ok(None);
    }
    let trailer: Value = serde_json::from_slice(payload)
        .map_err(|error| format!("Connect end-of-stream trailer is not JSON: {error}"))?;
    if !trailer.is_object() {
        return Err("Connect end-of-stream trailer is not a JSON object".to_string());
    }
    Ok(trailer
        .get("error")
        .filter(|error| !error.is_null())
        .map(error_text))
}

/// An end-of-stream trailer's metadata, each name (lowercased) with its first value.
///
/// # Errors
///
/// A trailer payload that is not JSON.
pub(crate) fn trailer_metadata(payload: &[u8]) -> Result<HashMap<String, String>, String> {
    if payload.is_empty() {
        return Ok(HashMap::new());
    }
    let trailer: Value = serde_json::from_slice(payload)
        .map_err(|error| format!("Connect end-of-stream trailer is not JSON: {error}"))?;
    Ok(trailer
        .get("metadata")
        .and_then(Value::as_object)
        .map_or_else(HashMap::new, |metadata| {
            metadata
                .iter()
                .filter_map(|(name, values)| {
                    let first = values.as_array()?.first()?.as_str()?;
                    Some((name.to_ascii_lowercase(), first.to_string()))
                })
                .collect()
        }))
}

/// A gRPC-Web trailers frame's `name: value` lines, names lowercased; `grpc-message` is
/// percent-decoded, as gRPC writes it.
pub(crate) fn grpc_trailers(payload: &[u8]) -> HashMap<String, String> {
    String::from_utf8_lossy(payload)
        .lines()
        .filter_map(|line| line.split_once(':'))
        .map(|(name, value)| {
            let name = name.trim().to_ascii_lowercase();
            let value = value.trim();
            let value = if name == "grpc-message" {
                percent_decoded(value)
            } else {
                value.to_string()
            };
            (name, value)
        })
        .collect()
}

/// `%XX` escapes decoded (an invalid escape is kept as written).
fn percent_decoded(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        let escaped = (bytes[index] == b'%')
            .then(|| bytes.get(index + 1..index + 3))
            .flatten()
            .and_then(|hex| u8::from_str_radix(std::str::from_utf8(hex).ok()?, 16).ok());
        if let Some(byte) = escaped {
            out.push(byte);
            index += 3;
        } else {
            out.push(bytes[index]);
            index += 1;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// `"<code>: <message>"` from a Connect error object (`{"code", "message"}`), the shape of both an
/// end-of-stream trailer's `error` and a unary call's error body.
pub(crate) fn error_text(error: &Value) -> String {
    let code = error
        .get("code")
        .and_then(Value::as_str)
        .unwrap_or("unknown");
    match error.get("message").and_then(Value::as_str) {
        Some(message) if !message.is_empty() => format!("{code}: {message}"),
        Some(_) | None => code.to_string(),
    }
}
