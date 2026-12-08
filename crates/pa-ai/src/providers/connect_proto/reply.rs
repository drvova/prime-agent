//! A reply message as the stream reads it: protobuf bytes walked by field-number path, or (a
//! unary or GET call in the JSON encoding) a JSON value walked by key path. A path segment that
//! meets a JSON array applies to each item, as a repeated protobuf field does.

use serde_json::Value;

use super::descriptor::{NumberPath, ReplyPath};
use super::wire;

/// One reply message.
#[derive(Clone, Copy)]
pub(crate) enum Reply<'a> {
    Proto(&'a [u8]),
    Json(&'a Value),
}

/// Every JSON value at `keys`, in order, descending into arrays.
fn json_all<'a>(value: &'a Value, keys: &[String], out: &mut Vec<&'a Value>) {
    match value {
        Value::Array(items) => {
            for item in items {
                json_all(item, keys, out);
            }
        }
        Value::Object(object) => {
            if let Some((first, rest)) = keys.split_first() {
                if let Some(next) = object.get(first) {
                    if rest.is_empty() {
                        match next {
                            Value::Array(items) => out.extend(items),
                            Value::Null
                            | Value::Bool(_)
                            | Value::Number(_)
                            | Value::String(_)
                            | Value::Object(_) => out.push(next),
                        }
                    } else {
                        json_all(next, rest, out);
                    }
                }
            }
        }
        Value::Null | Value::Bool(_) | Value::Number(_) | Value::String(_) => {}
    }
}

impl<'a> Reply<'a> {
    fn json_values(value: &'a Value, path: &ReplyPath) -> Vec<&'a Value> {
        let mut out = Vec::new();
        json_all(value, &path.keys, &mut out);
        out
    }

    /// The strings at `path`, concatenated in order (empty when absent).
    ///
    /// # Errors
    ///
    /// A malformed protobuf level or a value that is not UTF-8.
    pub(crate) fn strings(self, path: &ReplyPath) -> Result<String, String> {
        match self {
            Reply::Proto(bytes) => wire::strings_at(bytes, &path.fields),
            Reply::Json(value) => Ok(Self::json_values(value, path)
                .into_iter()
                .filter_map(Value::as_str)
                .collect()),
        }
    }

    /// The messages at `path` (a tool call's), in order.
    ///
    /// # Errors
    ///
    /// A malformed protobuf level.
    pub(crate) fn messages(self, path: &ReplyPath) -> Result<Vec<Reply<'a>>, String> {
        Ok(match self {
            Reply::Proto(bytes) => wire::find_all(bytes, &path.fields)?
                .into_iter()
                .filter_map(|value| match value {
                    wire::WireValue::Len(nested) => Some(Reply::Proto(nested)),
                    wire::WireValue::Varint(_)
                    | wire::WireValue::I64(_)
                    | wire::WireValue::I32(_) => None,
                })
                .collect(),
            Reply::Json(value) => Self::json_values(value, path)
                .into_iter()
                .map(Reply::Json)
                .collect(),
        })
    }

    /// Whether anything is at `path` (a done marker).
    ///
    /// # Errors
    ///
    /// A malformed protobuf level.
    pub(crate) fn has(self, path: &ReplyPath) -> Result<bool, String> {
        Ok(match self {
            Reply::Proto(bytes) => !wire::find_all(bytes, &path.fields)?.is_empty(),
            Reply::Json(value) => Self::json_values(value, path)
                .into_iter()
                .any(|value| !matches!(value, Value::Null | Value::Bool(false))),
        })
    }

    /// The last string or number at `path` as text (an error code's or a stop reason's value).
    ///
    /// # Errors
    ///
    /// A malformed protobuf level or a value that is not UTF-8.
    pub(crate) fn scalar_text(self, path: &ReplyPath) -> Result<Option<String>, String> {
        match self {
            Reply::Proto(bytes) => wire::last_scalar_text_at(bytes, &path.fields),
            Reply::Json(value) => {
                Ok(Self::json_values(value, path)
                    .into_iter()
                    .rev()
                    .find_map(|value| match value {
                        Value::String(text) => Some(text.clone()),
                        Value::Number(number) => Some(number.to_string()),
                        Value::Null | Value::Bool(_) | Value::Array(_) | Value::Object(_) => None,
                    }))
            }
        }
    }

    /// A usage count at its path: varints for a plain protobuf path, the declared type (packed or
    /// not) for a typed one; in JSON, the last number (or a number written as a string, as
    /// protobuf's JSON mapping writes 64-bit integers).
    ///
    /// # Errors
    ///
    /// A malformed protobuf level, or a negative count.
    pub(crate) fn count(self, usage: &NumberPath) -> Result<Option<u64>, String> {
        let negative = |count: &dyn std::fmt::Display| {
            format!(
                "Connect response usage count at path {} is {count}, not a count",
                usage.path.text
            )
        };
        match self {
            Reply::Proto(bytes) => {
                let Some(wire) = usage.wire else {
                    return wire::last_varint_at(bytes, &usage.path.fields);
                };
                wire::last_number_at(bytes, &usage.path.fields, wire)?
                    .map(|count| u64::try_from(count).map_err(|_| negative(&count)))
                    .transpose()
            }
            Reply::Json(value) => Self::json_values(value, &usage.path)
                .into_iter()
                .rev()
                .find_map(|value| match value {
                    Value::Number(number) => Some(number.to_string()),
                    Value::String(text) => Some(text.clone()),
                    Value::Null | Value::Bool(_) | Value::Array(_) | Value::Object(_) => None,
                })
                .map(|text| text.parse::<u64>().map_err(|_| negative(&text)))
                .transpose(),
        }
    }
}
