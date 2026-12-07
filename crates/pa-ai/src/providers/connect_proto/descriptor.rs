//! The `compat.connect` descriptor: everything a Connect provider's wire contract needs (its
//! service and method, headers, the request message's field layout and where a response
//! message keeps its text, tool calls, usage and done marker) is data in the user's
//! `models.json`, parsed and validated here. Every error names the offending key by its path
//! under `compat.connect`.

use std::collections::BTreeMap;

use serde::Deserialize;
use serde_json::{Map, Value};

use super::wire::MAX_FIELD_NUMBER;

/// The key under a model's `compat` that holds the descriptor.
pub(crate) const COMPAT_KEY: &str = "connect";

/// A validated descriptor.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Descriptor {
    pub service: String,
    pub method: String,
    pub content_type: String,
    pub streaming: bool,
    pub compression: Compression,
    pub headers: Vec<(String, String)>,
    pub dynamic_headers: Vec<(String, String)>,
    pub request: Vec<FieldSpec>,
    pub response: ResponseSpec,
}

/// The encoding of the request's frames.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Compression {
    Identity,
    Gzip,
}

/// One request field: its label (for errors), number, and what it carries.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct FieldSpec {
    pub name: String,
    pub field: u32,
    pub kind: FieldKind,
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum FieldKind {
    /// A string, bytes, bool, varint or json field, from a source or a constant.
    Scalar { ty: ScalarType, value: ValueSource },
    /// A nested message, in the same scope as its parent.
    Message(Vec<FieldSpec>),
    /// One nested message per item of a list.
    Repeated {
        from: ListSource,
        fields: Vec<FieldSpec>,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ScalarType {
    String,
    Bytes,
    Bool,
    Varint,
    Json,
}

/// Where a scalar's value comes from.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum ValueSource {
    Constant(Value),
    /// A request value; a text source written as a varint goes through `map`.
    From {
        source: Source,
        map: Option<BTreeMap<String, u64>>,
    },
}

/// The request values a field can carry, each readable in one scope.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Source {
    ModelId,
    SystemPrompt,
    SessionId,
    MaxTokens,
    Reasoning,
    Role,
    Text,
    Thinking,
    ToolCallId,
    ToolName,
    IsError,
    CallId,
    CallName,
    CallArguments,
    ToolDefName,
    ToolDescription,
    ToolParameters,
}

/// The lists a repeated message iterates.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ListSource {
    Messages,
    Tools,
    ToolCalls,
}

/// What a source's value is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SourceValue {
    Text,
    Number,
    Flag,
    Json,
}

/// The item a field list is read against.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Scope {
    Request,
    Message,
    ToolCall,
    Tool,
}

impl Scope {
    fn sources(self) -> &'static [(&'static str, Source, SourceValue)] {
        match self {
            Scope::Request => &[
                ("modelId", Source::ModelId, SourceValue::Text),
                ("systemPrompt", Source::SystemPrompt, SourceValue::Text),
                ("sessionId", Source::SessionId, SourceValue::Text),
                ("maxTokens", Source::MaxTokens, SourceValue::Number),
                ("reasoning", Source::Reasoning, SourceValue::Text),
            ],
            Scope::Message => &[
                ("role", Source::Role, SourceValue::Text),
                ("text", Source::Text, SourceValue::Text),
                ("thinking", Source::Thinking, SourceValue::Text),
                ("toolCallId", Source::ToolCallId, SourceValue::Text),
                ("toolName", Source::ToolName, SourceValue::Text),
                ("isError", Source::IsError, SourceValue::Flag),
            ],
            Scope::ToolCall => &[
                ("id", Source::CallId, SourceValue::Text),
                ("name", Source::CallName, SourceValue::Text),
                ("arguments", Source::CallArguments, SourceValue::Json),
            ],
            Scope::Tool => &[
                ("name", Source::ToolDefName, SourceValue::Text),
                ("description", Source::ToolDescription, SourceValue::Text),
                ("parameters", Source::ToolParameters, SourceValue::Json),
            ],
        }
    }

    fn lists(self) -> &'static [(&'static str, ListSource, Scope)] {
        match self {
            Scope::Request => &[
                ("messages", ListSource::Messages, Scope::Message),
                ("tools", ListSource::Tools, Scope::Tool),
            ],
            Scope::Message => &[("toolCalls", ListSource::ToolCalls, Scope::ToolCall)],
            Scope::ToolCall | Scope::Tool => &[],
        }
    }

    fn name(self) -> &'static str {
        match self {
            Scope::Request => "request",
            Scope::Message => "message",
            Scope::ToolCall => "tool call",
            Scope::Tool => "tool",
        }
    }
}

/// Where a response message keeps what the stream reads, as field-number paths.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct ResponseSpec {
    pub text: Vec<u32>,
    pub thinking: Option<Vec<u32>>,
    pub tool_calls: Option<ToolCallSpec>,
    pub usage_input: Option<Vec<u32>>,
    pub usage_output: Option<Vec<u32>>,
    pub done: Option<Vec<u32>>,
    pub delta_mode: DeltaMode,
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
struct RawDescriptor {
    service: String,
    method: String,
    content_type: Option<String>,
    streaming: Option<bool>,
    compression: Option<String>,
    headers: Option<BTreeMap<String, String>>,
    dynamic_headers: Option<BTreeMap<String, String>>,
    request: Value,
    response: Value,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RawRequest {
    root: Vec<Value>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RawField {
    name: String,
    field: u32,
    #[serde(rename = "type")]
    ty: String,
    from: Option<String>,
    value: Option<Value>,
    map: Option<BTreeMap<String, u64>>,
    fields: Option<Vec<Value>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct RawResponse {
    text: String,
    thinking: Option<String>,
    tool_calls: Option<RawToolCalls>,
    usage: Option<RawUsage>,
    done: Option<String>,
    delta_mode: Option<String>,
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
    input: Option<String>,
    output: Option<String>,
}

/// The placeholders a `dynamicHeaders` value may use.
pub(crate) const TEMPLATES: &[&str] = &["{{sessionId}}", "{{clientVersion}}", "{{modelId}}"];

fn shape<T: serde::de::DeserializeOwned>(value: &Value, at: &str) -> Result<T, String> {
    serde_json::from_value(value.clone()).map_err(|error| format!("{at}: {error}"))
}

/// Parse and validate the descriptor held in a model's `compat` object.
///
/// # Errors
///
/// A missing descriptor, or the first problem found, naming its key by path.
pub(crate) fn from_compat(compat: Option<&Map<String, Value>>) -> Result<Descriptor, String> {
    let value = compat
        .and_then(|compat| compat.get(COMPAT_KEY))
        .ok_or_else(|| {
            "connect-proto model has no \"compat.connect\" descriptor in models.json".to_string()
        })?;
    parse(value)
}

/// Parse and validate a `compat.connect` value.
///
/// # Errors
///
/// The first problem found, naming its key by path.
pub(crate) fn parse(value: &Value) -> Result<Descriptor, String> {
    let raw: RawDescriptor = shape(value, "compat.connect")?;
    for (key, text) in [("service", &raw.service), ("method", &raw.method)] {
        if text.trim().is_empty() || text.contains('/') {
            return Err(format!(
                "compat.connect.{key}: must be a non-empty name without '/'"
            ));
        }
    }
    let streaming = raw.streaming.unwrap_or(true);
    let content_type = raw.content_type.unwrap_or_else(|| {
        if streaming {
            "application/connect+proto"
        } else {
            "application/proto"
        }
        .to_string()
    });
    let compression = match raw.compression.as_deref() {
        None | Some("identity") => Compression::Identity,
        Some("gzip") => Compression::Gzip,
        Some(other) => {
            return Err(format!(
            "compat.connect.compression: unsupported encoding \"{other}\" (expected \"identity\" or \"gzip\")"
        ))
        }
    };
    let dynamic_headers: Vec<(String, String)> = raw
        .dynamic_headers
        .unwrap_or_default()
        .into_iter()
        .collect();
    for (name, template) in &dynamic_headers {
        let mut rest = template.as_str();
        while let Some(start) = rest.find("{{") {
            let placeholder = rest[start..]
                .find("}}")
                .map(|end| &rest[start..start + end + 2])
                .ok_or_else(|| {
                    format!("compat.connect.dynamicHeaders.{name}: unclosed \"{{{{\"")
                })?;
            if !TEMPLATES.contains(&placeholder) {
                return Err(format!(
                    "compat.connect.dynamicHeaders.{name}: unknown placeholder {placeholder} (expected one of {})",
                    TEMPLATES.join(", ")
                ));
            }
            rest = &rest[start + placeholder.len()..];
        }
    }
    let request: RawRequest = shape(&raw.request, "compat.connect.request")?;
    if request.root.is_empty() {
        return Err("compat.connect.request.root: lists no fields".to_string());
    }
    let request = field_list(&request.root, Scope::Request, "compat.connect.request.root")?;
    let response = response_spec(&raw.response)?;
    Ok(Descriptor {
        service: raw.service,
        method: raw.method,
        content_type,
        streaming,
        compression,
        headers: raw.headers.unwrap_or_default().into_iter().collect(),
        dynamic_headers,
        request,
        response,
    })
}

fn field_list(items: &[Value], scope: Scope, at: &str) -> Result<Vec<FieldSpec>, String> {
    let mut out: Vec<FieldSpec> = Vec::with_capacity(items.len());
    for (index, item) in items.iter().enumerate() {
        let at = format!("{at}[{index}]");
        let spec = field_spec(item, scope, &at)?;
        if out.iter().any(|earlier| earlier.field == spec.field) {
            return Err(format!(
                "{at}: field number {} is used twice in one message",
                spec.field
            ));
        }
        out.push(spec);
    }
    Ok(out)
}

fn field_spec(item: &Value, scope: Scope, at: &str) -> Result<FieldSpec, String> {
    let raw: RawField = shape(item, at)?;
    if !(1..=MAX_FIELD_NUMBER).contains(&raw.field) {
        return Err(format!(
            "{at}.field: {} is outside 1..={MAX_FIELD_NUMBER}",
            raw.field
        ));
    }
    let kind = match raw.ty.as_str() {
        "message" | "repeated message" => {
            if raw.value.is_some() || raw.map.is_some() {
                return Err(format!(
                    "{at}: a {} field takes \"fields\", not \"value\" or \"map\"",
                    raw.ty
                ));
            }
            let fields = raw
                .fields
                .ok_or_else(|| format!("{at}: a {} field needs \"fields\"", raw.ty))?;
            if raw.ty == "message" {
                if raw.from.is_some() {
                    return Err(format!(
                        "{at}.from: a message field reads its parent's item; use \"repeated message\" to iterate a list"
                    ));
                }
                FieldKind::Message(field_list(&fields, scope, &format!("{at}.fields"))?)
            } else {
                let from = raw
                    .from
                    .ok_or_else(|| format!("{at}: a repeated message field needs \"from\""))?;
                let &(_, list, item_scope) = scope
                    .lists()
                    .iter()
                    .find(|(name, _, _)| *name == from)
                    .ok_or_else(|| {
                        format!(
                            "{at}.from: \"{from}\" is not a list in the {} scope (expected one of: {})",
                            scope.name(),
                            names(scope.lists().iter().map(|(name, _, _)| *name))
                        )
                    })?;
                FieldKind::Repeated {
                    from: list,
                    fields: field_list(&fields, item_scope, &format!("{at}.fields"))?,
                }
            }
        }
        "string" => scalar_kind(&raw, ScalarType::String, scope, at)?,
        "bytes" => scalar_kind(&raw, ScalarType::Bytes, scope, at)?,
        "bool" => scalar_kind(&raw, ScalarType::Bool, scope, at)?,
        "varint" => scalar_kind(&raw, ScalarType::Varint, scope, at)?,
        "json" => scalar_kind(&raw, ScalarType::Json, scope, at)?,
        other => {
            return Err(format!(
                "{at}.type: unknown type \"{other}\" (expected one of: string, bytes, bool, varint, message, repeated message, json)"
            ))
        }
    };
    Ok(FieldSpec {
        name: raw.name,
        field: raw.field,
        kind,
    })
}

fn names<'a>(items: impl Iterator<Item = &'a str>) -> String {
    items.collect::<Vec<_>>().join(", ")
}

fn scalar_kind(
    raw: &RawField,
    ty: ScalarType,
    scope: Scope,
    at: &str,
) -> Result<FieldKind, String> {
    if raw.fields.is_some() {
        return Err(format!("{at}.fields: only a message field has fields"));
    }
    let value = match (&raw.from, &raw.value) {
        (Some(_), Some(_)) => return Err(format!("{at}: give \"from\" or \"value\", not both")),
        (None, None) => return Err(format!("{at}: needs \"from\" or \"value\"")),
        (None, Some(value)) => {
            if raw.map.is_some() {
                return Err(format!("{at}.map: only a \"from\" field maps its value"));
            }
            let fits = match ty {
                ScalarType::String | ScalarType::Bytes => value.is_string(),
                ScalarType::Bool => value.is_boolean(),
                ScalarType::Varint => value.is_u64(),
                ScalarType::Json => value.is_object(),
            };
            if !fits {
                return Err(format!("{at}.value: does not fit type \"{}\"", raw.ty));
            }
            ValueSource::Constant(value.clone())
        }
        (Some(from), None) => {
            let &(_, source, source_value) = scope
                .sources()
                .iter()
                .find(|(name, _, _)| *name == from)
                .ok_or_else(|| {
                    format!(
                        "{at}.from: unknown source \"{from}\" in the {} scope (expected one of: {})",
                        scope.name(),
                        names(scope.sources().iter().map(|(name, _, _)| *name))
                    )
                })?;
            let mapped = ty == ScalarType::Varint && source_value == SourceValue::Text;
            if raw.map.is_some() != mapped {
                return Err(if mapped {
                    format!("{at}: a varint field from the text source \"{from}\" needs \"map\"")
                } else {
                    format!("{at}.map: only a varint field from a text source maps its value")
                });
            }
            let fits = match ty {
                ScalarType::String => {
                    matches!(source_value, SourceValue::Text | SourceValue::Json)
                }
                ScalarType::Bytes => source_value == SourceValue::Text,
                ScalarType::Bool => source_value == SourceValue::Flag,
                ScalarType::Varint => {
                    matches!(source_value, SourceValue::Number | SourceValue::Text)
                }
                ScalarType::Json => source_value == SourceValue::Json,
            };
            if !fits {
                return Err(format!(
                    "{at}.from: source \"{from}\" cannot be written as type \"{}\"",
                    raw.ty
                ));
            }
            ValueSource::From {
                source,
                map: raw.map.clone(),
            }
        }
    };
    Ok(FieldKind::Scalar { ty, value })
}

fn path(text: &str, at: &str) -> Result<Vec<u32>, String> {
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

fn response_spec(value: &Value) -> Result<ResponseSpec, String> {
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
    Ok(ResponseSpec {
        text: path(&raw.text, "compat.connect.response.text")?,
        thinking: optional_path(raw.thinking.as_ref(), "compat.connect.response.thinking")?,
        tool_calls,
        usage_input: optional_path(usage.input.as_ref(), "compat.connect.response.usage.input")?,
        usage_output: optional_path(
            usage.output.as_ref(),
            "compat.connect.response.usage.output",
        )?,
        done: optional_path(raw.done.as_ref(), "compat.connect.response.done")?,
        delta_mode,
    })
}

impl Descriptor {
    /// Whether any request field carries the reasoning level.
    pub(crate) fn declares_reasoning(&self) -> bool {
        fn walk(fields: &[FieldSpec]) -> bool {
            fields.iter().any(|spec| match &spec.kind {
                FieldKind::Scalar {
                    value:
                        ValueSource::From {
                            source: Source::Reasoning,
                            ..
                        },
                    ..
                } => true,
                FieldKind::Scalar { .. } => false,
                FieldKind::Message(fields) | FieldKind::Repeated { fields, .. } => walk(fields),
            })
        }
        walk(&self.request)
    }
}
