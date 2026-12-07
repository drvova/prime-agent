//! The protobuf wire format, as far as a descriptor-driven chat protocol needs it: fields are
//! written as varints (zigzag for `sint`), fixed-width little-endian values (`fixed`, `sfixed`,
//! `float`, `double`) or length-delimited bytes (strings, bytes, nested messages, packed
//! repeated scalars); a `json` value is written as a `google.protobuf.Struct`. Reading walks a
//! message by field-number path; a typed number reads its own wire type, packed or not.

use serde_json::{Map, Value};

/// The largest field number protobuf allows (2^29 - 1).
pub(crate) const MAX_FIELD_NUMBER: u32 = (1 << 29) - 1;

const WIRE_VARINT: u8 = 0;
const WIRE_I64: u8 = 1;
const WIRE_LEN: u8 = 2;
const WIRE_I32: u8 = 5;

/// One field value as read off the wire.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum WireValue<'a> {
    Varint(u64),
    I64(u64),
    Len(&'a [u8]),
    I32(u32),
}

pub(crate) fn put_varint(out: &mut Vec<u8>, mut value: u64) {
    while value >= 0x80 {
        out.push(u8::try_from(value & 0x7f).expect("seven bits fit a byte") | 0x80);
        value >>= 7;
    }
    out.push(u8::try_from(value).expect("under 0x80"));
}

fn put_tag(out: &mut Vec<u8>, field: u32, wire_type: u8) {
    put_varint(out, (u64::from(field) << 3) | u64::from(wire_type));
}

pub(crate) fn put_varint_field(out: &mut Vec<u8>, field: u32, value: u64) {
    put_tag(out, field, WIRE_VARINT);
    put_varint(out, value);
}

pub(crate) fn put_fixed32_field(out: &mut Vec<u8>, field: u32, bytes: [u8; 4]) {
    put_tag(out, field, WIRE_I32);
    out.extend_from_slice(&bytes);
}

pub(crate) fn put_fixed64_field(out: &mut Vec<u8>, field: u32, bytes: [u8; 8]) {
    put_tag(out, field, WIRE_I64);
    out.extend_from_slice(&bytes);
}

/// Protobuf's zigzag mapping of a signed value (`sint32`, `sint64`): 0, -1, 1, -2 … to 0, 1, 2,
/// 3 …
pub(crate) fn zigzag(value: i64) -> u64 {
    // Zigzag is defined on the two's-complement bits.
    u64::from_ne_bytes(((value << 1) ^ (value >> 63)).to_ne_bytes())
}

/// The inverse of [`zigzag`].
pub(crate) fn unzigzag(value: u64) -> i64 {
    let half = i64::from_ne_bytes((value >> 1).to_ne_bytes());
    if value & 1 == 0 {
        half
    } else {
        !half
    }
}

pub(crate) fn put_len_field(out: &mut Vec<u8>, field: u32, bytes: &[u8]) {
    put_tag(out, field, WIRE_LEN);
    put_varint(out, bytes.len() as u64);
    out.extend_from_slice(bytes);
}

/// A JSON object as a `google.protobuf.Struct` message body: `map<string, Value> fields = 1`.
pub(crate) fn encode_struct(object: &Map<String, Value>) -> Vec<u8> {
    let mut out = Vec::new();
    for (key, value) in object {
        let mut entry = Vec::new();
        put_len_field(&mut entry, 1, key.as_bytes());
        put_len_field(&mut entry, 2, &encode_struct_value(value));
        put_len_field(&mut out, 1, &entry);
    }
    out
}

/// A JSON value as a `google.protobuf.Value` message body (its `kind` oneof).
fn encode_struct_value(value: &Value) -> Vec<u8> {
    let mut out = Vec::new();
    match value {
        Value::Null => put_varint_field(&mut out, 1, 0),
        Value::Number(number) => {
            put_tag(&mut out, 2, WIRE_I64);
            out.extend_from_slice(&number.as_f64().unwrap_or(0.0).to_le_bytes());
        }
        Value::String(text) => put_len_field(&mut out, 3, text.as_bytes()),
        Value::Bool(flag) => put_varint_field(&mut out, 4, u64::from(*flag)),
        Value::Object(object) => put_len_field(&mut out, 5, &encode_struct(object)),
        Value::Array(items) => {
            let mut list = Vec::new();
            for item in items {
                put_len_field(&mut list, 1, &encode_struct_value(item));
            }
            put_len_field(&mut out, 6, &list);
        }
    }
    out
}

/// Read one varint at `*pos`, advancing it.
///
/// # Errors
///
/// A varint that runs past the buffer or past ten bytes.
pub(crate) fn get_varint(bytes: &[u8], pos: &mut usize) -> Result<u64, String> {
    let mut value = 0u64;
    for shift in (0..64).step_by(7) {
        let Some(&byte) = bytes.get(*pos) else {
            return Err("protobuf varint runs past the end of the message".to_string());
        };
        *pos += 1;
        value |= u64::from(byte & 0x7f) << shift;
        if byte & 0x80 == 0 {
            return Ok(value);
        }
    }
    Err("protobuf varint is longer than ten bytes".to_string())
}

fn take<'a>(bytes: &'a [u8], pos: &mut usize, len: usize) -> Result<&'a [u8], String> {
    let end = pos
        .checked_add(len)
        .filter(|end| *end <= bytes.len())
        .ok_or_else(|| "protobuf field runs past the end of the message".to_string())?;
    let slice = &bytes[*pos..end];
    *pos = end;
    Ok(slice)
}

/// Every field of one message level, in wire order.
///
/// # Errors
///
/// A truncated field, a field number of zero, or a wire type protobuf no longer uses (groups).
pub(crate) fn fields(bytes: &[u8]) -> Result<Vec<(u32, WireValue<'_>)>, String> {
    let mut out = Vec::new();
    let mut pos = 0;
    while pos < bytes.len() {
        let tag = get_varint(bytes, &mut pos)?;
        let field = u32::try_from(tag >> 3)
            .ok()
            .filter(|field| (1..=MAX_FIELD_NUMBER).contains(field))
            .ok_or_else(|| format!("protobuf field number {} is out of range", tag >> 3))?;
        let wire_type = u8::try_from(tag & 0x7).expect("three bits fit a byte");
        let value = match wire_type {
            WIRE_VARINT => WireValue::Varint(get_varint(bytes, &mut pos)?),
            WIRE_I64 => {
                let raw = take(bytes, &mut pos, 8)?;
                WireValue::I64(u64::from_le_bytes(raw.try_into().expect("eight bytes")))
            }
            WIRE_LEN => {
                let len = usize::try_from(get_varint(bytes, &mut pos)?)
                    .map_err(|_| "protobuf length overflows".to_string())?;
                WireValue::Len(take(bytes, &mut pos, len)?)
            }
            WIRE_I32 => {
                let raw = take(bytes, &mut pos, 4)?;
                WireValue::I32(u32::from_le_bytes(raw.try_into().expect("four bytes")))
            }
            other => {
                return Err(format!(
                    "protobuf field {field} has unsupported wire type {other}"
                ))
            }
        };
        out.push((field, value));
    }
    Ok(out)
}

/// Every value at `path` (field numbers, outermost first) in wire order: each segment but the
/// last descends into the length-delimited occurrences of that field as nested messages.
///
/// # Errors
///
/// A level along the path that is not a well-formed message.
pub(crate) fn find_all<'a>(message: &'a [u8], path: &[u32]) -> Result<Vec<WireValue<'a>>, String> {
    let Some((&first, rest)) = path.split_first() else {
        return Ok(Vec::new());
    };
    let mut out = Vec::new();
    for (field, value) in fields(message)? {
        if field != first {
            continue;
        }
        if rest.is_empty() {
            out.push(value);
        } else if let WireValue::Len(nested) = value {
            out.extend(find_all(nested, rest)?);
        }
    }
    Ok(out)
}

/// The UTF-8 strings at `path`, concatenated in wire order (empty when absent).
///
/// # Errors
///
/// A malformed level, or a value at `path` that is not valid UTF-8 bytes.
pub(crate) fn strings_at(message: &[u8], path: &[u32]) -> Result<String, String> {
    let mut out = String::new();
    for value in find_all(message, path)? {
        if let WireValue::Len(bytes) = value {
            out.push_str(std::str::from_utf8(bytes).map_err(|_| {
                format!(
                    "protobuf field at path {} is not UTF-8 text",
                    path_text(path)
                )
            })?);
        }
    }
    Ok(out)
}

/// The last varint at `path`, if any.
///
/// # Errors
///
/// A malformed level.
pub(crate) fn last_varint_at(message: &[u8], path: &[u32]) -> Result<Option<u64>, String> {
    Ok(find_all(message, path)?
        .into_iter()
        .rev()
        .find_map(|value| match value {
            WireValue::Varint(number) => Some(number),
            WireValue::I64(_) | WireValue::Len(_) | WireValue::I32(_) => None,
        }))
}

/// How a typed number is read off the wire.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum NumberWire {
    Varint,
    Sint,
    Fixed32,
    Sfixed32,
    Fixed64,
    Sfixed64,
}

/// The last number at `path` read as `ty`: a value of the type's own wire type, or the last item
/// of a packed run (a length-delimited value at the path), so a packed and an unpacked repeated
/// field read alike. Values of another wire type are skipped.
///
/// # Errors
///
/// A malformed level, or a packed run that ends inside a value.
pub(crate) fn last_number_at(
    message: &[u8],
    path: &[u32],
    ty: NumberWire,
) -> Result<Option<i128>, String> {
    let mut last = None;
    for value in find_all(message, path)? {
        match (ty, value) {
            (NumberWire::Varint, WireValue::Varint(number))
            | (NumberWire::Fixed64, WireValue::I64(number)) => last = Some(i128::from(number)),
            (NumberWire::Sint, WireValue::Varint(number)) => {
                last = Some(i128::from(unzigzag(number)));
            }
            (NumberWire::Fixed32, WireValue::I32(number)) => last = Some(i128::from(number)),
            (NumberWire::Sfixed32, WireValue::I32(number)) => {
                last = Some(i128::from(i32::from_le_bytes(number.to_le_bytes())));
            }
            (NumberWire::Sfixed64, WireValue::I64(number)) => {
                last = Some(i128::from(i64::from_le_bytes(number.to_le_bytes())));
            }
            (_, WireValue::Len(packed)) => {
                let mut pos = 0;
                while pos < packed.len() {
                    last = Some(match ty {
                        NumberWire::Varint => i128::from(get_varint(packed, &mut pos)?),
                        NumberWire::Sint => i128::from(unzigzag(get_varint(packed, &mut pos)?)),
                        NumberWire::Fixed32 | NumberWire::Sfixed32 => {
                            let raw: [u8; 4] =
                                take(packed, &mut pos, 4)?.try_into().expect("four bytes");
                            if ty == NumberWire::Fixed32 {
                                i128::from(u32::from_le_bytes(raw))
                            } else {
                                i128::from(i32::from_le_bytes(raw))
                            }
                        }
                        NumberWire::Fixed64 | NumberWire::Sfixed64 => {
                            let raw: [u8; 8] =
                                take(packed, &mut pos, 8)?.try_into().expect("eight bytes");
                            if ty == NumberWire::Fixed64 {
                                i128::from(u64::from_le_bytes(raw))
                            } else {
                                i128::from(i64::from_le_bytes(raw))
                            }
                        }
                    });
                }
            }
            (
                NumberWire::Varint
                | NumberWire::Sint
                | NumberWire::Fixed32
                | NumberWire::Sfixed32
                | NumberWire::Fixed64
                | NumberWire::Sfixed64,
                WireValue::Varint(_) | WireValue::I64(_) | WireValue::I32(_),
            ) => {}
        }
    }
    Ok(last)
}

/// The last string or varint at `path` as text (a varint in decimal), if any: an error code's or
/// a stop reason's wire value.
///
/// # Errors
///
/// A malformed level, or a string value that is not UTF-8.
pub(crate) fn last_scalar_text_at(message: &[u8], path: &[u32]) -> Result<Option<String>, String> {
    let Some(value) = find_all(message, path)?
        .into_iter()
        .rev()
        .find(|value| matches!(value, WireValue::Varint(_) | WireValue::Len(_)))
    else {
        return Ok(None);
    };
    Ok(Some(match value {
        WireValue::Varint(number) => number.to_string(),
        WireValue::Len(bytes) => String::from_utf8(bytes.to_vec()).map_err(|_| {
            format!(
                "protobuf field at path {} is not UTF-8 text",
                path_text(path)
            )
        })?,
        WireValue::I64(_) | WireValue::I32(_) => return Ok(None),
    }))
}

/// A path as the descriptor writes it (`"1.2"`).
pub(crate) fn path_text(path: &[u32]) -> String {
    path.iter()
        .map(u32::to_string)
        .collect::<Vec<_>>()
        .join(".")
}
