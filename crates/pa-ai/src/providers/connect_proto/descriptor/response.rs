//! The response half of the descriptor: where a reply message keeps its text, thinking, tool
//! calls, usage, done marker, error and stop reason (field-number paths), and which response
//! headers and end-of-stream trailers carry an error or the usage.

use std::collections::BTreeMap;

use serde::Deserialize;
use serde_json::Value;

use super::{shape, ScalarType};
use crate::providers::connect_proto::wire::{NumberWire, MAX_FIELD_NUMBER};
use crate::types::StopReason;

/// Where a response message keeps what the stream reads, as field-number paths.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct ResponseSpec {
    /// One or more paths, their text concatenated in this order.
    pub text: Vec<Vec<u32>>,
    pub thinking: Option<Vec<u32>>,
    pub tool_calls: Option<ToolCallSpec>,
    pub usage_input: Option<NumberPath>,
    pub usage_output: Option<NumberPath>,
    pub done: Option<Vec<u32>>,
    pub delta_mode: DeltaMode,
    /// An error's message and code in an ordinary frame: either ends the stream with it.
    pub error_message: Option<Vec<u32>>,
    pub error_code: Option<Vec<u32>>,
    pub stop_reason: Option<StopReasonSpec>,
    /// What the response headers carry, by (lowercase) name.
    pub headers: MetaSpec,
    /// What the end-of-stream trailers carry, by (lowercase) name.
    pub trailers: MetaSpec,
}

/// A stop reason's path and the agent stop reason each wire value (a string, or a varint as
/// decimal text) means; an unmapped value is reported as-is.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct StopReasonSpec {
    pub path: Vec<u32>,
    pub map: BTreeMap<String, StopReason>,
}

/// The header (or trailer) names an error and the usage counts are read from.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct MetaSpec {
    pub error_message: Option<String>,
    pub error_code: Option<String>,
    pub usage_input: Option<String>,
    pub usage_output: Option<String>,
}

impl MetaSpec {
    pub(crate) fn is_empty(&self) -> bool {
        *self == MetaSpec::default()
    }
}

/// A number's path in a response message and its wire type: a plain path string reads varints
/// (`wire: None`); the `{"path", "type"}` form reads its type, packed or unpacked.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct NumberPath {
    pub path: Vec<u32>,
    pub wire: Option<NumberWire>,
}

/// A tool call message's path and, inside it, its id, name and JSON-text arguments.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct ToolCallSpec {
    pub path: Vec<u32>,
    pub id: Vec<u32>,
    pub name: Vec<u32>,
    pub arguments: Vec<u32>,
}

/// Whether each response's text is the next piece (`delta`) or everything so far (`cumulative`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum DeltaMode {
    Delta,
    Cumulative,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct RawResponse {
    text: Value,
    thinking: Option<String>,
    tool_calls: Option<RawToolCalls>,
    usage: Option<RawUsage>,
    done: Option<String>,
    delta_mode: Option<String>,
    error_message: Option<String>,
    error_code: Option<String>,
    stop_reason: Option<RawStopReason>,
    headers: Option<RawMeta>,
    trailers: Option<RawMeta>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RawStopReason {
    path: String,
    map: BTreeMap<String, String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct RawMeta {
    error_message: Option<String>,
    error_code: Option<String>,
    usage: Option<RawMetaUsage>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RawMetaUsage {
    input: Option<String>,
    output: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RawToolCalls {
    path: String,
    id: String,
    name: String,
    arguments: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RawUsage {
    input: Option<Value>,
    output: Option<Value>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RawNumberPath {
    path: String,
    #[serde(rename = "type")]
    ty: String,
}

pub(super) fn path(text: &str, at: &str) -> Result<Vec<u32>, String> {
    text.split('.')
        .map(|segment| {
            segment
                .parse::<u32>()
                .ok()
                .filter(|field| (1..=MAX_FIELD_NUMBER).contains(field))
        })
        .collect::<Option<Vec<u32>>>()
        .ok_or_else(|| {
            format!("{at}: invalid path \"{text}\" (field numbers joined by '.', e.g. \"1.2\")")
        })
}

fn optional_path(text: Option<&String>, at: &str) -> Result<Option<Vec<u32>>, String> {
    text.map(|text| path(text, at)).transpose()
}

/// A usage count's path: a path string (varints), or `{"path", "type"}` naming its integer type.
fn number_path(value: Option<&Value>, at: &str) -> Result<Option<NumberPath>, String> {
    let Some(value) = value else {
        return Ok(None);
    };
    if let Some(text) = value.as_str() {
        return Ok(Some(NumberPath {
            path: path(text, at)?,
            wire: None,
        }));
    }
    let raw: RawNumberPath = shape(value, at)?;
    let wire = match ScalarType::named(&raw.ty) {
        Some(ScalarType::Varint) => NumberWire::Varint,
        Some(ScalarType::Sint32 | ScalarType::Sint64) => NumberWire::Sint,
        Some(ScalarType::Fixed32) => NumberWire::Fixed32,
        Some(ScalarType::Sfixed32) => NumberWire::Sfixed32,
        Some(ScalarType::Fixed64) => NumberWire::Fixed64,
        Some(ScalarType::Sfixed64) => NumberWire::Sfixed64,
        Some(
            ScalarType::String
            | ScalarType::Bytes
            | ScalarType::Bool
            | ScalarType::Json
            | ScalarType::Float
            | ScalarType::Double,
        )
        | None => {
            return Err(format!(
                "{at}.type: a count is read as one of: varint, fixed32, fixed64, sfixed32, sfixed64, sint32, sint64 (not \"{}\")",
                raw.ty
            ))
        }
    };
    Ok(Some(NumberPath {
        path: path(&raw.path, &format!("{at}.path"))?,
        wire: Some(wire),
    }))
}

pub(super) fn response_spec(value: &Value) -> Result<ResponseSpec, String> {
    let raw: RawResponse = shape(value, "compat.connect.response")?;
    let tool_calls = raw
        .tool_calls
        .map(|calls| {
            let at = "compat.connect.response.toolCalls";
            Ok::<_, String>(ToolCallSpec {
                path: path(&calls.path, &format!("{at}.path"))?,
                id: path(&calls.id, &format!("{at}.id"))?,
                name: path(&calls.name, &format!("{at}.name"))?,
                arguments: path(&calls.arguments, &format!("{at}.arguments"))?,
            })
        })
        .transpose()?;
    let delta_mode = match raw.delta_mode.as_deref() {
        None | Some("delta") => DeltaMode::Delta,
        Some("cumulative") => DeltaMode::Cumulative,
        Some(other) => {
            return Err(format!(
                "compat.connect.response.deltaMode: unknown mode \"{other}\" (expected \"delta\" or \"cumulative\")"
            ))
        }
    };
    let usage = raw.usage.unwrap_or(RawUsage {
        input: None,
        output: None,
    });
    let text = match &raw.text {
        Value::String(text) => vec![path(text, "compat.connect.response.text")?],
        Value::Array(items) if !items.is_empty() => items
            .iter()
            .enumerate()
            .map(|(index, item)| {
                let at = format!("compat.connect.response.text[{index}]");
                item.as_str()
                    .ok_or_else(|| format!("{at}: must be a path string"))
                    .and_then(|text| path(text, &at))
            })
            .collect::<Result<_, _>>()?,
        Value::Null | Value::Bool(_) | Value::Number(_) | Value::Array(_) | Value::Object(_) => {
            return Err(
                "compat.connect.response.text: must be a path, or a non-empty list of paths"
                    .to_string(),
            )
        }
    };
    let stop_reason = raw
        .stop_reason
        .map(|stop| {
            let at = "compat.connect.response.stopReason";
            let map = stop
                .map
                .into_iter()
                .map(|(wire, reason)| {
                    let reason = match reason.as_str() {
                        "stop" => StopReason::Stop,
                        "length" => StopReason::Length,
                        "toolUse" => StopReason::ToolUse,
                        "error" => StopReason::Error,
                        other => {
                            return Err(format!(
                                "{at}.map.{wire}: unknown stop reason \"{other}\" (expected one of: stop, length, toolUse, error)"
                            ))
                        }
                    };
                    Ok((wire, reason))
                })
                .collect::<Result<_, String>>()?;
            Ok::<_, String>(StopReasonSpec {
                path: path(&stop.path, &format!("{at}.path"))?,
                map,
            })
        })
        .transpose()?;
    Ok(ResponseSpec {
        text,
        thinking: optional_path(raw.thinking.as_ref(), "compat.connect.response.thinking")?,
        tool_calls,
        usage_input: number_path(usage.input.as_ref(), "compat.connect.response.usage.input")?,
        usage_output: number_path(
            usage.output.as_ref(),
            "compat.connect.response.usage.output",
        )?,
        done: optional_path(raw.done.as_ref(), "compat.connect.response.done")?,
        delta_mode,
        error_message: optional_path(
            raw.error_message.as_ref(),
            "compat.connect.response.errorMessage",
        )?,
        error_code: optional_path(raw.error_code.as_ref(), "compat.connect.response.errorCode")?,
        stop_reason,
        headers: meta(raw.headers, "compat.connect.response.headers")?,
        trailers: meta(raw.trailers, "compat.connect.response.trailers")?,
    })
}

/// The names a `headers` or `trailers` block reads, lowercased; each must be a header name.
fn meta(raw: Option<RawMeta>, at: &str) -> Result<MetaSpec, String> {
    let Some(raw) = raw else {
        return Ok(MetaSpec::default());
    };
    let usage = raw.usage.unwrap_or(RawMetaUsage {
        input: None,
        output: None,
    });
    let name = |value: Option<String>, key: &str| {
        value
            .map(|name| {
                if http::HeaderName::from_bytes(name.as_bytes()).is_err() {
                    return Err(format!("{at}.{key}: \"{name}\" is not a valid header name"));
                }
                Ok(name.to_ascii_lowercase())
            })
            .transpose()
    };
    Ok(MetaSpec {
        error_message: name(raw.error_message, "errorMessage")?,
        error_code: name(raw.error_code, "errorCode")?,
        usage_input: name(usage.input, "usage.input")?,
        usage_output: name(usage.output, "usage.output")?,
    })
}
