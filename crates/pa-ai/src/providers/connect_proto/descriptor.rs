//! The `compat.connect` descriptor: everything a Connect provider's wire contract needs (its
//! service and method, headers, the request message's field layout and where a response
//! message keeps its text, tool calls, usage and done marker) is data in the user's
//! `models.json`, parsed and validated here. Every error names the offending key by its path
//! under `compat.connect`.

use std::collections::BTreeMap;

use serde::Deserialize;
use serde_json::{Map, Value};

use super::derived::{check_signature, SALTED_KEY_DIGEST, SIGNATURES};
use super::wire::MAX_FIELD_NUMBER;

mod response;

use response::response_spec;
pub(crate) use response::{DeltaMode, MetaSpec, NumberPath, ReplyPath, ResponseSpec};

/// The key under a model's `compat` that holds the descriptor.
pub(crate) const COMPAT_KEY: &str = "connect";

/// A validated descriptor.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Descriptor {
    pub service: String,
    pub method: String,
    pub protocol: Protocol,
    pub encoding: Encoding,
    pub content_type: String,
    /// Whether the request and replies are enveloped frames (every protocol but the unary and
    /// GET calls).
    pub streaming: bool,
    pub compression: Compression,
    pub headers: Vec<(String, String)>,
    pub dynamic_headers: Vec<(String, String)>,
    pub auth: Auth,
    pub request: Vec<FieldSpec>,
    /// A full-duplex call's later messages (each tool result), read against the request with
    /// its `messages` holding only that result; `None` uses `request`.
    pub follow_up: Option<Vec<FieldSpec>>,
    pub response: ResponseSpec,
}

/// The wire protocol a call speaks.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Protocol {
    /// A server-streaming Connect call: one request frame, reply frames, an end-of-stream
    /// trailer.
    ConnectStream,
    /// A unary Connect call: one bare message each way.
    ConnectUnary,
    /// A unary Connect call as a GET, its message in the query.
    ConnectGet,
    /// gRPC-Web: enveloped frames each way, the reply ending in a trailers frame.
    GrpcWeb,
    /// A full-duplex Connect call: the request message, then each tool result as a later
    /// message on the same stream, the replies read between them.
    ConnectBidi,
}

/// How messages are written: protobuf, or (a unary or GET call) JSON keyed by field names.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Encoding {
    Proto,
    Json,
}

/// How the API key reaches the server.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Auth {
    /// `authorization: Bearer <key>` (no `auth` block).
    Bearer,
    /// The key in the named header, after `scheme` and a space when the scheme is not empty.
    Header { name: String, scheme: String },
    /// No auth header: a signature alone authenticates, and the key may be absent.
    None,
}

/// The encoding of the request's frames.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Compression {
    Identity,
    Gzip,
}

/// One request field: its label (for errors), number, what it carries, and the `oneof` group it
/// belongs to (at most one field of a group is written: the first, in declaration order, that
/// has a value).
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct FieldSpec {
    pub name: String,
    pub field: u32,
    pub kind: FieldKind,
    pub oneof: Option<String>,
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum FieldKind {
    /// A scalar field, from a source or a constant.
    Scalar { ty: ScalarType, value: ValueSource },
    /// A repeated scalar: from a constant list, or a source's one value as a one-item list.
    /// Numeric and bool items are written packed unless `packed` is false.
    RepeatedScalar {
        ty: ScalarType,
        packed: bool,
        value: ValueSource,
    },
    /// A `map<key,value>`: one entry message (key = 1, value = 2) per pair of a constant object
    /// or a JSON-object source, in its order.
    Map {
        key: ScalarType,
        value_ty: ScalarType,
        value: ValueSource,
    },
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
    Fixed32,
    Fixed64,
    Sfixed32,
    Sfixed64,
    Sint32,
    Sint64,
    Float,
    Double,
}

/// Every scalar type by its descriptor name.
const SCALAR_TYPES: &[(&str, ScalarType)] = &[
    ("string", ScalarType::String),
    ("bytes", ScalarType::Bytes),
    ("bool", ScalarType::Bool),
    ("varint", ScalarType::Varint),
    ("json", ScalarType::Json),
    ("fixed32", ScalarType::Fixed32),
    ("fixed64", ScalarType::Fixed64),
    ("sfixed32", ScalarType::Sfixed32),
    ("sfixed64", ScalarType::Sfixed64),
    ("sint32", ScalarType::Sint32),
    ("sint64", ScalarType::Sint64),
    ("float", ScalarType::Float),
    ("double", ScalarType::Double),
];

impl ScalarType {
    fn named(name: &str) -> Option<Self> {
        SCALAR_TYPES
            .iter()
            .find(|(known, _)| *known == name)
            .map(|(_, ty)| *ty)
    }

    /// A whole-number type, written from a number source.
    fn is_integer(self) -> bool {
        match self {
            ScalarType::Varint
            | ScalarType::Fixed32
            | ScalarType::Fixed64
            | ScalarType::Sfixed32
            | ScalarType::Sfixed64
            | ScalarType::Sint32
            | ScalarType::Sint64 => true,
            ScalarType::String
            | ScalarType::Bytes
            | ScalarType::Bool
            | ScalarType::Json
            | ScalarType::Float
            | ScalarType::Double => false,
        }
    }

    /// A type protobuf writes packed when repeated (every numeric type, and bool).
    fn is_packable(self) -> bool {
        self.is_integer()
            || matches!(
                self,
                ScalarType::Bool | ScalarType::Float | ScalarType::Double
            )
    }

    /// Whether a JSON constant is a value of this type.
    fn fits(self, value: &Value) -> bool {
        let signed = |range: std::ops::RangeInclusive<i64>| {
            value.as_i64().is_some_and(|number| range.contains(&number))
        };
        match self {
            ScalarType::String | ScalarType::Bytes => value.is_string(),
            ScalarType::Bool => value.is_boolean(),
            ScalarType::Varint | ScalarType::Fixed64 => value.is_u64(),
            ScalarType::Json => value.is_object(),
            ScalarType::Fixed32 => value
                .as_u64()
                .is_some_and(|number| u32::try_from(number).is_ok()),
            ScalarType::Sfixed32 | ScalarType::Sint32 => {
                signed(i64::from(i32::MIN)..=i64::from(i32::MAX))
            }
            ScalarType::Sfixed64 | ScalarType::Sint64 => value.is_i64(),
            ScalarType::Float | ScalarType::Double => value.is_number(),
        }
    }

    /// Whether a map key of this type can be written from a JSON object's key text.
    fn reads_key(self, key: &str) -> bool {
        match self {
            ScalarType::String => true,
            ScalarType::Bool => matches!(key, "true" | "false"),
            ScalarType::Varint
            | ScalarType::Fixed32
            | ScalarType::Fixed64
            | ScalarType::Sfixed32
            | ScalarType::Sfixed64
            | ScalarType::Sint32
            | ScalarType::Sint64 => key
                .parse::<i64>()
                .map(Value::from)
                .or_else(|_| key.parse::<u64>().map(Value::from))
                .is_ok_and(|number| self.fits(&number)),
            ScalarType::Bytes | ScalarType::Json | ScalarType::Float | ScalarType::Double => false,
        }
    }
}

/// Where a scalar's value comes from.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum ValueSource {
    Constant(Value),
    /// A request value; a text source written as a varint goes through `map`. `default` is
    /// written when the source has no value on an item.
    From {
        source: Source,
        map: Option<BTreeMap<String, u64>>,
        default: Option<Value>,
    },
    /// A string field's text with its placeholders substituted; `default` is written when a
    /// placeholder has no value on an item.
    Template {
        pieces: Vec<TemplatePiece>,
        default: Option<Value>,
    },
}

/// One piece of a body `template`: literal text, a source read on the field's own item, a
/// request source read from any depth, or a placeholder only headers otherwise use (the client
/// version, a key digest, the checksum scramble).
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum TemplatePiece {
    Literal(String),
    Item(Source),
    Request(Source),
    Header(String),
}

/// The request values a field can carry, each readable in one scope. `Uuid`, `UuidPerItem` and
/// `TimestampMillis` are generated by the request rather than read from the conversation.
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
    /// A random UUID, drawn afresh for each field that reads it.
    Uuid,
    /// A random UUID, one per item of the list being iterated, shared by that item's fields.
    UuidPerItem,
    /// The request's one clock reading, in unix milliseconds.
    TimestampMillis,
    /// The same reading in unix seconds.
    TimestampSeconds,
    /// The same reading as UTC ISO 8601 text with milliseconds.
    TimestampIso8601,
    /// The session's stable UUID, derived from its id (none without one).
    SessionUuid,
    /// A content block's kind: `text`, `image`, `toolCall`, `toolResult` or `thinking`.
    Kind,
    /// An image's (or an image block's) mime type.
    MimeType,
    /// An image's (or an image block's) data: its bytes in a `bytes` field, base64 text in a
    /// `string` field.
    Data,
    /// A text block's text, or a tool result block's joined text.
    BlockText,
    /// A tool call block's id, or the call a tool result block answers.
    BlockId,
    /// A tool call block's tool name, or a tool result block's.
    BlockName,
    /// A tool call block's arguments.
    BlockArguments,
}

impl Source {
    /// Whether every item this source is read on gives it a value, so a `oneof` field after one
    /// that reads it could never be written.
    fn always_resolves(self) -> bool {
        match self {
            Source::ModelId
            | Source::Role
            | Source::Text
            | Source::CallId
            | Source::CallName
            | Source::CallArguments
            | Source::ToolDefName
            | Source::ToolDescription
            | Source::ToolParameters
            | Source::Uuid
            | Source::UuidPerItem
            | Source::TimestampMillis
            | Source::TimestampSeconds
            | Source::TimestampIso8601
            | Source::Kind => true,
            Source::SystemPrompt
            | Source::SessionUuid
            | Source::MimeType
            | Source::Data
            | Source::BlockText
            | Source::BlockId
            | Source::BlockName
            | Source::BlockArguments
            | Source::SessionId
            | Source::MaxTokens
            | Source::Reasoning
            | Source::Thinking
            | Source::ToolCallId
            | Source::ToolName
            | Source::IsError => false,
        }
    }

    /// Whether the request generates this value rather than reading it from the conversation.
    pub(crate) fn is_generated(self) -> bool {
        match self {
            Source::Uuid | Source::UuidPerItem | Source::TimestampMillis => true,
            Source::ModelId
            | Source::SystemPrompt
            | Source::SessionId
            | Source::MaxTokens
            | Source::Reasoning
            | Source::Role
            | Source::Text
            | Source::Thinking
            | Source::ToolCallId
            | Source::ToolName
            | Source::IsError
            | Source::CallId
            | Source::CallName
            | Source::CallArguments
            | Source::ToolDefName
            | Source::ToolDescription
            | Source::ToolParameters
            | Source::TimestampSeconds
            | Source::TimestampIso8601
            | Source::SessionUuid
            | Source::Kind
            | Source::MimeType
            | Source::Data
            | Source::BlockText
            | Source::BlockId
            | Source::BlockName
            | Source::BlockArguments => false,
        }
    }
}

/// The lists a repeated message iterates.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ListSource {
    Messages,
    Tools,
    ToolCalls,
    /// A message's images, in order (a tool result's included).
    Images,
    /// A message's content blocks, in order.
    Blocks,
}

/// What a source's value is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SourceValue {
    Text,
    Number,
    Flag,
    Json,
    /// A clock reading: decimal text in a `string` field, the number itself in a `varint` field.
    Timestamp,
    /// Binary data: its bytes in a `bytes` field, base64 text in a `string` field.
    Binary,
}

/// The item a field list is read against.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Scope {
    Request,
    Message,
    ToolCall,
    Tool,
    Image,
    Block,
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
                ("uuid", Source::Uuid, SourceValue::Text),
                (
                    "timestampMillis",
                    Source::TimestampMillis,
                    SourceValue::Timestamp,
                ),
                (
                    "timestampSeconds",
                    Source::TimestampSeconds,
                    SourceValue::Timestamp,
                ),
                (
                    "timestampIso8601",
                    Source::TimestampIso8601,
                    SourceValue::Text,
                ),
                ("sessionUuid", Source::SessionUuid, SourceValue::Text),
            ],
            Scope::Message => &[
                ("role", Source::Role, SourceValue::Text),
                ("text", Source::Text, SourceValue::Text),
                ("thinking", Source::Thinking, SourceValue::Text),
                ("toolCallId", Source::ToolCallId, SourceValue::Text),
                ("toolName", Source::ToolName, SourceValue::Text),
                ("isError", Source::IsError, SourceValue::Flag),
                ("uuidPerItem", Source::UuidPerItem, SourceValue::Text),
            ],
            Scope::ToolCall => &[
                ("id", Source::CallId, SourceValue::Text),
                ("name", Source::CallName, SourceValue::Text),
                ("arguments", Source::CallArguments, SourceValue::Json),
                ("uuidPerItem", Source::UuidPerItem, SourceValue::Text),
            ],
            Scope::Tool => &[
                ("name", Source::ToolDefName, SourceValue::Text),
                ("description", Source::ToolDescription, SourceValue::Text),
                ("parameters", Source::ToolParameters, SourceValue::Json),
                ("uuidPerItem", Source::UuidPerItem, SourceValue::Text),
            ],
            Scope::Image => &[
                ("mimeType", Source::MimeType, SourceValue::Text),
                ("data", Source::Data, SourceValue::Binary),
                ("uuidPerItem", Source::UuidPerItem, SourceValue::Text),
            ],
            Scope::Block => &[
                ("kind", Source::Kind, SourceValue::Text),
                ("text", Source::BlockText, SourceValue::Text),
                ("thinking", Source::Thinking, SourceValue::Text),
                ("mimeType", Source::MimeType, SourceValue::Text),
                ("data", Source::Data, SourceValue::Binary),
                ("id", Source::BlockId, SourceValue::Text),
                ("name", Source::BlockName, SourceValue::Text),
                ("arguments", Source::BlockArguments, SourceValue::Json),
                ("isError", Source::IsError, SourceValue::Flag),
                ("uuidPerItem", Source::UuidPerItem, SourceValue::Text),
            ],
        }
    }

    fn lists(self) -> &'static [(&'static str, ListSource, Scope)] {
        match self {
            Scope::Request => &[
                ("messages", ListSource::Messages, Scope::Message),
                ("tools", ListSource::Tools, Scope::Tool),
            ],
            Scope::Message => &[
                ("toolCalls", ListSource::ToolCalls, Scope::ToolCall),
                ("images", ListSource::Images, Scope::Image),
                ("blocks", ListSource::Blocks, Scope::Block),
            ],
            Scope::ToolCall | Scope::Tool | Scope::Image | Scope::Block => &[],
        }
    }

    fn name(self) -> &'static str {
        match self {
            Scope::Request => "request",
            Scope::Message => "message",
            Scope::ToolCall => "tool call",
            Scope::Tool => "tool",
            Scope::Image => "image",
            Scope::Block => "block",
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct RawDescriptor {
    service: String,
    method: String,
    content_type: Option<String>,
    streaming: Option<bool>,
    protocol: Option<String>,
    encoding: Option<String>,
    follow_up: Option<Value>,
    compression: Option<String>,
    headers: Option<BTreeMap<String, String>>,
    dynamic_headers: Option<BTreeMap<String, String>>,
    auth: Option<RawAuth>,
    request: Value,
    response: Value,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RawAuth {
    header: Option<String>,
    scheme: Option<String>,
    none: Option<bool>,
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
    oneof: Option<String>,
    packed: Option<bool>,
    default: Option<Value>,
    template: Option<String>,
}

/// The placeholders a `dynamicHeaders` value may use, besides the salted key digest
/// (`{{sha256ApiKey:<salt>}}`, [`SALTED_KEY_DIGEST`]).
pub(crate) const TEMPLATES: &[&str] = &[
    "{{sessionId}}",
    "{{clientVersion}}",
    "{{modelId}}",
    "{{sha256ApiKey}}",
    "{{uuid}}",
    "{{timestampSeconds}}",
    "{{checksumScramble}}",
    "{{timestampMillis}}",
    "{{timestampIso8601}}",
    "{{sessionUuid}}",
];

/// The placeholders whose value the request derives (from its key, its clock or its random
/// source) rather than reads, the salted key digest among them.
const DERIVED_TEMPLATES: &[&str] = &[
    "{{sha256ApiKey}}",
    "{{uuid}}",
    "{{timestampSeconds}}",
    "{{checksumScramble}}",
    "{{timestampMillis}}",
    "{{timestampIso8601}}",
    "{{sessionUuid}}",
    SALTED_KEY_DIGEST,
];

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
#[expect(
    clippy::too_many_lines,
    reason = "the descriptor's top-level keys, checked in order, each naming its own key"
)]
pub(crate) fn parse(value: &Value) -> Result<Descriptor, String> {
    let raw: RawDescriptor = shape(value, "compat.connect")?;
    for (key, text) in [("service", &raw.service), ("method", &raw.method)] {
        if text.trim().is_empty() || text.contains('/') {
            return Err(format!(
                "compat.connect.{key}: must be a non-empty name without '/'"
            ));
        }
    }
    let protocol = match (raw.protocol.as_deref(), raw.streaming) {
        (None, None | Some(true)) => Protocol::ConnectStream,
        (None, Some(false)) => Protocol::ConnectUnary,
        (Some(name), streaming) => {
            let protocol = match name {
                "connect-stream" => Protocol::ConnectStream,
                "connect-unary" => Protocol::ConnectUnary,
                "connect-get" => Protocol::ConnectGet,
                "grpc-web" => Protocol::GrpcWeb,
                "connect-bidi" => Protocol::ConnectBidi,
                other => {
                    return Err(format!(
                        "compat.connect.protocol: unknown protocol \"{other}\" (expected one of: connect-stream, connect-unary, connect-get, grpc-web, connect-bidi)"
                    ))
                }
            };
            let framed = !matches!(protocol, Protocol::ConnectUnary | Protocol::ConnectGet);
            if streaming.is_some_and(|streaming| streaming != framed) {
                return Err(format!(
                    "compat.connect.streaming: contradicts protocol \"{name}\"; leave it out"
                ));
            }
            protocol
        }
    };
    let streaming = !matches!(protocol, Protocol::ConnectUnary | Protocol::ConnectGet);
    let encoding = match (raw.encoding.as_deref(), protocol) {
        (None | Some("proto"), _) => Encoding::Proto,
        (Some("json"), Protocol::ConnectUnary | Protocol::ConnectGet) => Encoding::Json,
        (Some("json"), _) => {
            return Err(
                "compat.connect.encoding: \"json\" is for the connect-unary and connect-get protocols"
                    .to_string(),
            )
        }
        (Some(other), _) => {
            return Err(format!(
                "compat.connect.encoding: unknown encoding \"{other}\" (expected \"proto\" or \"json\")"
            ))
        }
    };
    let content_type = raw.content_type.unwrap_or_else(|| {
        match (protocol, encoding) {
            (Protocol::ConnectStream | Protocol::ConnectBidi, _) => "application/connect+proto",
            (Protocol::ConnectUnary | Protocol::ConnectGet, Encoding::Proto) => "application/proto",
            (Protocol::ConnectUnary | Protocol::ConnectGet, Encoding::Json) => "application/json",
            (Protocol::GrpcWeb, _) => "application/grpc-web+proto",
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
            if let Some(checked) = check_signature(placeholder) {
                checked
                    .map_err(|error| format!("compat.connect.dynamicHeaders.{name}: {error}"))?;
            } else if let Some(salt) = placeholder
                .strip_prefix(SALTED_KEY_DIGEST)
                .and_then(|salt| salt.strip_suffix("}}"))
            {
                if !salt
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-')
                {
                    return Err(format!(
                        "compat.connect.dynamicHeaders.{name}: placeholder {placeholder} has a salt outside [A-Za-z0-9_-]"
                    ));
                }
            } else if !TEMPLATES.contains(&placeholder) {
                return Err(format!(
                    "compat.connect.dynamicHeaders.{name}: unknown placeholder {placeholder} (expected one of {}, {SALTED_KEY_DIGEST}<salt>}}}}, {}<parts>}}}}, {}<parts>}}}})",
                    TEMPLATES.join(", "),
                    SIGNATURES[0],
                    SIGNATURES[1]
                ));
            }
            rest = &rest[start + placeholder.len()..];
        }
    }
    let auth = match raw.auth {
        None => Auth::Bearer,
        Some(RawAuth {
            none: Some(true),
            header: None,
            scheme: None,
        }) => Auth::None,
        Some(RawAuth {
            none: None | Some(false),
            header: Some(name),
            scheme,
        }) => {
            if http::HeaderName::from_bytes(name.as_bytes()).is_err() {
                return Err(format!(
                    "compat.connect.auth.header: \"{name}\" is not a valid header name"
                ));
            }
            Auth::Header {
                name,
                scheme: scheme.unwrap_or_default(),
            }
        }
        Some(_) => {
            return Err(
                "compat.connect.auth: give \"header\" (and an optional \"scheme\"), or \"none\": true alone"
                    .to_string(),
            )
        }
    };
    let request: RawRequest = shape(&raw.request, "compat.connect.request")?;
    if request.root.is_empty() {
        return Err("compat.connect.request.root: lists no fields".to_string());
    }
    let request = field_list(&request.root, Scope::Request, "compat.connect.request.root")?;
    let follow_up = match (raw.follow_up, protocol) {
        (None, _) => None,
        (Some(follow_up), Protocol::ConnectBidi) => {
            let follow_up: RawRequest = shape(&follow_up, "compat.connect.followUp")?;
            Some(field_list(
                &follow_up.root,
                Scope::Request,
                "compat.connect.followUp.root",
            )?)
        }
        (Some(_), _) => {
            return Err(
                "compat.connect.followUp: only the connect-bidi protocol sends later messages"
                    .to_string(),
            )
        }
    };
    let response = response_spec(&raw.response, encoding)?;
    if protocol == Protocol::ConnectBidi && response.done.is_none() {
        return Err(
            "compat.connect.response.done: the connect-bidi protocol needs a done marker to end each turn"
                .to_string(),
        );
    }
    Ok(Descriptor {
        service: raw.service,
        method: raw.method,
        protocol,
        encoding,
        content_type,
        streaming,
        compression,
        headers: raw.headers.unwrap_or_default().into_iter().collect(),
        dynamic_headers,
        auth,
        request,
        follow_up,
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
        if let Some(group) = &spec.oneof {
            if group.is_empty() {
                return Err(format!("{at}.oneof: names no group"));
            }
            if matches!(
                spec.kind,
                FieldKind::Repeated { .. }
                    | FieldKind::RepeatedScalar { .. }
                    | FieldKind::Map { .. }
            ) {
                return Err(format!(
                    "{at}.oneof: a repeated or map field cannot be in a oneof"
                ));
            }
            if let Some(earlier) = out
                .iter()
                .find(|earlier| earlier.oneof.as_ref() == Some(group) && earlier.always_written())
            {
                return Err(format!(
                    "{at}: oneof \"{group}\" could never set this field: \"{}\" before it always has a value",
                    earlier.name
                ));
            }
        }
        out.push(spec);
    }
    Ok(out)
}

#[expect(
    clippy::too_many_lines,
    reason = "one dispatch over the descriptor's field types, each arm its own checks"
)]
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
            if raw.packed.is_some() {
                return Err(format!(
                    "{at}.packed: only a repeated scalar field is packed"
                ));
            }
            if raw.default.is_some() || raw.template.is_some() {
                return Err(format!(
                    "{at}: a {} field takes \"fields\", not \"default\" or \"template\"",
                    raw.ty
                ));
            }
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
        other => {
            let unknown = || {
                format!(
                    "{at}.type: unknown type \"{other}\" (expected one of: string, bytes, bool, varint, message, repeated message, json, {}, repeated <scalar>, map<key,value>)",
                    names(SCALAR_TYPES[5..].iter().map(|(name, _)| *name))
                )
            };
            if raw.packed.is_some() && !other.starts_with("repeated ") {
                return Err(format!(
                    "{at}.packed: only a repeated scalar field is packed"
                ));
            }
            if let Some(item) = other.strip_prefix("repeated ") {
                let ty = ScalarType::named(item).ok_or_else(unknown)?;
                if raw.packed == Some(true) && !ty.is_packable() {
                    return Err(format!(
                        "{at}.packed: a repeated {item} field cannot be packed (only numbers and bools are)"
                    ));
                }
                let value = scalar_value(&raw, ty, scope, at, Shape::List)?;
                FieldKind::RepeatedScalar {
                    ty,
                    packed: ty.is_packable() && raw.packed != Some(false),
                    value,
                }
            } else if let Some(pair) = other
                .strip_prefix("map<")
                .and_then(|pair| pair.strip_suffix('>'))
            {
                let (key, value_ty) = pair
                    .split_once(',')
                    .map(|(key, value)| (key.trim(), value.trim()))
                    .and_then(|(key, value)| {
                        Some((ScalarType::named(key)?, ScalarType::named(value)?))
                    })
                    .ok_or_else(unknown)?;
                if !(key.is_integer() || matches!(key, ScalarType::String | ScalarType::Bool)) {
                    return Err(format!(
                        "{at}.type: a map key is a string, bool or integer type, not \"{}\"",
                        pair.split_once(',').map_or(pair, |(key, _)| key.trim())
                    ));
                }
                let value = scalar_value(&raw, value_ty, scope, at, Shape::Map(key))?;
                FieldKind::Map {
                    key,
                    value_ty,
                    value,
                }
            } else {
                let ty = ScalarType::named(other).ok_or_else(unknown)?;
                FieldKind::Scalar {
                    ty,
                    value: scalar_value(&raw, ty, scope, at, Shape::One)?,
                }
            }
        }
    };
    Ok(FieldSpec {
        name: raw.name,
        field: raw.field,
        kind,
        oneof: raw.oneof,
    })
}

/// How many values a scalar field writes: one, a list, or a map's pairs keyed by `key`.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Shape {
    One,
    List,
    Map(ScalarType),
}

impl Shape {
    /// Whether a JSON constant is a value of this shape of `ty`: one value, a list of them, or
    /// an object whose keys read as the map's key type.
    fn fits(self, ty: ScalarType, value: &Value) -> bool {
        match self {
            Shape::One => ty.fits(value),
            Shape::List => value
                .as_array()
                .is_some_and(|items| items.iter().all(|item| ty.fits(item))),
            Shape::Map(key) => value.as_object().is_some_and(|pairs| {
                pairs
                    .iter()
                    .all(|(name, item)| key.reads_key(name) && ty.fits(item))
            }),
        }
    }
}

fn names<'a>(items: impl Iterator<Item = &'a str>) -> String {
    items.collect::<Vec<_>>().join(", ")
}

#[expect(
    clippy::too_many_lines,
    reason = "one check per way a scalar gets its value: a template, a constant, or a source"
)]
fn scalar_value(
    raw: &RawField,
    ty: ScalarType,
    scope: Scope,
    at: &str,
    shape: Shape,
) -> Result<ValueSource, String> {
    if raw.fields.is_some() {
        return Err(format!("{at}.fields: only a message field has fields"));
    }
    if let Some(default) = &raw.default {
        if raw.from.is_none() && raw.template.is_none() {
            return Err(format!(
                "{at}.default: only a \"from\" or \"template\" field has a default"
            ));
        }
        if !shape.fits(ty, default) {
            return Err(format!("{at}.default: does not fit type \"{}\"", raw.ty));
        }
    }
    if let Some(template) = &raw.template {
        if raw.from.is_some() || raw.value.is_some() || raw.map.is_some() {
            return Err(format!(
                "{at}: a \"template\" field takes no \"from\", \"value\" or \"map\""
            ));
        }
        if ty != ScalarType::String || shape != Shape::One {
            return Err(format!(
                "{at}.template: only a string field is filled from a template"
            ));
        }
        return Ok(ValueSource::Template {
            pieces: template_pieces(template, scope, &format!("{at}.template"))?,
            default: raw.default.clone(),
        });
    }
    match (&raw.from, &raw.value) {
        (Some(_), Some(_)) => Err(format!("{at}: give \"from\" or \"value\", not both")),
        (None, None) => Err(format!("{at}: needs \"from\" or \"value\"")),
        (None, Some(value)) => {
            if raw.map.is_some() {
                return Err(format!("{at}.map: only a \"from\" field maps its value"));
            }
            if !shape.fits(ty, value) {
                return Err(format!("{at}.value: does not fit type \"{}\"", raw.ty));
            }
            Ok(ValueSource::Constant(value.clone()))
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
            let mapped = ty == ScalarType::Varint
                && !matches!(shape, Shape::Map(_))
                && source_value == SourceValue::Text;
            if raw.map.is_some() != mapped {
                return Err(if mapped {
                    format!("{at}: a varint field from the text source \"{from}\" needs \"map\"")
                } else {
                    format!("{at}.map: only a varint field from a text source maps its value")
                });
            }
            let fits = match shape {
                // A map reads a JSON object's pairs, each value checked as it is written.
                Shape::Map(_) => source_value == SourceValue::Json,
                Shape::One | Shape::List => match ty {
                    ScalarType::String => matches!(
                        source_value,
                        SourceValue::Text
                            | SourceValue::Json
                            | SourceValue::Timestamp
                            | SourceValue::Binary
                    ),
                    ScalarType::Bytes => {
                        matches!(source_value, SourceValue::Text | SourceValue::Binary)
                    }
                    ScalarType::Bool => source_value == SourceValue::Flag,
                    ScalarType::Varint => matches!(
                        source_value,
                        SourceValue::Number | SourceValue::Text | SourceValue::Timestamp
                    ),
                    ScalarType::Fixed32
                    | ScalarType::Fixed64
                    | ScalarType::Sfixed32
                    | ScalarType::Sfixed64
                    | ScalarType::Sint32
                    | ScalarType::Sint64
                    | ScalarType::Float
                    | ScalarType::Double => {
                        matches!(source_value, SourceValue::Number | SourceValue::Timestamp)
                    }
                    ScalarType::Json => source_value == SourceValue::Json,
                },
            };
            if !fits {
                return Err(format!(
                    "{at}.from: source \"{from}\" cannot be written as type \"{}\"",
                    raw.ty
                ));
            }
            Ok(ValueSource::From {
                source,
                map: raw.map.clone(),
                default: raw.default.clone(),
            })
        }
    }
}

/// Split a body template into its pieces. A placeholder names a source of the field's own item,
/// then a request source, then one of the header-only placeholders (`{{clientVersion}}`, the key
/// digests, `{{checksumScramble}}`); anything else is refused, listing what the field can use.
fn template_pieces(template: &str, scope: Scope, at: &str) -> Result<Vec<TemplatePiece>, String> {
    const HEADER_ONLY: &[&str] = &["clientVersion", "sha256ApiKey", "checksumScramble"];
    let mut pieces = Vec::new();
    let mut rest = template;
    while let Some(start) = rest.find("{{") {
        let end = rest[start..]
            .find("}}")
            .map(|end| start + end + 2)
            .ok_or_else(|| format!("{at}: unclosed \"{{{{\""))?;
        if start > 0 {
            pieces.push(TemplatePiece::Literal(rest[..start].to_string()));
        }
        let placeholder = &rest[start..end];
        let name = &placeholder[2..placeholder.len() - 2];
        let find = |scope: Scope| {
            scope
                .sources()
                .iter()
                .find(|(known, _, _)| *known == name)
                .map(|(_, source, _)| *source)
        };
        let piece = if let Some(source) = find(scope) {
            TemplatePiece::Item(source)
        } else if let Some(source) = find(Scope::Request) {
            TemplatePiece::Request(source)
        } else if HEADER_ONLY.contains(&name)
            || name.strip_prefix("sha256ApiKey:").is_some_and(|salt| {
                salt.bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-')
            })
        {
            TemplatePiece::Header(placeholder.to_string())
        } else {
            let mut known: Vec<&str> = scope.sources().iter().map(|(known, _, _)| *known).collect();
            for (request, _, _) in Scope::Request.sources() {
                if !known.contains(request) {
                    known.push(request);
                }
            }
            known.extend(HEADER_ONLY);
            return Err(format!(
                "{at}: unknown placeholder {placeholder} (expected one of: {}, sha256ApiKey:<salt>)",
                known.join(", ")
            ));
        };
        pieces.push(piece);
        rest = &rest[end..];
    }
    if !rest.is_empty() {
        pieces.push(TemplatePiece::Literal(rest.to_string()));
    }
    Ok(pieces)
}

impl FieldSpec {
    /// Whether this field is written on every item it is read on.
    fn always_written(&self) -> bool {
        match &self.kind {
            FieldKind::Scalar {
                value:
                    ValueSource::Constant(_)
                    | ValueSource::From {
                        default: Some(_), ..
                    }
                    | ValueSource::Template {
                        default: Some(_), ..
                    },
                ..
            }
            | FieldKind::Message(_) => true,
            FieldKind::Scalar {
                value: ValueSource::From { source, .. },
                ..
            } => source.always_resolves(),
            FieldKind::Scalar {
                value: ValueSource::Template { pieces, .. },
                ..
            } => pieces.iter().all(|piece| match piece {
                TemplatePiece::Literal(_) => true,
                TemplatePiece::Item(source) | TemplatePiece::Request(source) => {
                    source.always_resolves()
                }
                TemplatePiece::Header(_) => false,
            }),
            FieldKind::Repeated { .. }
            | FieldKind::RepeatedScalar { .. }
            | FieldKind::Map { .. } => false,
        }
    }
}

impl Descriptor {
    /// Whether any request field uses a field type past the first set (fixed, sfixed, sint,
    /// float or double; a repeated scalar; a map; a `oneof`) or a usage count is read typed.
    pub(crate) fn uses_field_types(&self) -> bool {
        fn walk(fields: &[FieldSpec]) -> bool {
            fields.iter().any(|spec| {
                spec.oneof.is_some()
                    || match &spec.kind {
                        FieldKind::Scalar { ty, .. } => !matches!(
                            ty,
                            ScalarType::String
                                | ScalarType::Bytes
                                | ScalarType::Bool
                                | ScalarType::Varint
                                | ScalarType::Json
                        ),
                        FieldKind::RepeatedScalar { .. } | FieldKind::Map { .. } => true,
                        FieldKind::Message(fields) | FieldKind::Repeated { fields, .. } => {
                            walk(fields)
                        }
                    }
            })
        }
        walk(&self.request)
            || [&self.response.usage_input, &self.response.usage_output]
                .into_iter()
                .flatten()
                .any(|usage| usage.wire.is_some())
    }

    /// Whether the request is signed (a dynamic header with a `{{sha256:…}}` or
    /// `{{hmacSha256:…}}` placeholder) or names its own auth.
    pub(crate) fn signs_or_sets_auth(&self) -> bool {
        self.auth != Auth::Bearer
            || self
                .dynamic_headers
                .iter()
                .any(|(_, template)| SIGNATURES.iter().any(|prefix| template.contains(prefix)))
    }

    /// Whether the call speaks a protocol past the Connect stream and unary calls (a GET,
    /// gRPC-Web, a full-duplex call) or writes JSON.
    pub(crate) fn uses_new_protocol(&self) -> bool {
        matches!(
            self.protocol,
            Protocol::ConnectGet | Protocol::GrpcWeb | Protocol::ConnectBidi
        ) || self.encoding == Encoding::Json
    }

    /// Whether the response is read past text, tool calls, usage and done: an error or stop
    /// reason path, text split over several paths, or headers or trailers read by name.
    pub(crate) fn reads_response_rules(&self) -> bool {
        let response = &self.response;
        response.text.len() > 1
            || response.error_message.is_some()
            || response.error_code.is_some()
            || response.stop_reason.is_some()
            || !response.headers.is_empty()
            || !response.trailers.is_empty()
    }

    /// Whether any dynamic header derives its value from the key, the clock or a random id.
    pub(crate) fn derives_headers(&self) -> bool {
        self.dynamic_headers.iter().any(|(_, template)| {
            DERIVED_TEMPLATES
                .iter()
                .any(|placeholder| template.contains(placeholder))
        })
    }

    /// Whether any request field, at any depth, reads a source `wanted` accepts (in a template
    /// too).
    pub(crate) fn reads(&self, wanted: impl Fn(Source) -> bool + Copy) -> bool {
        fn walk(fields: &[FieldSpec], wanted: impl Fn(Source) -> bool + Copy) -> bool {
            fields.iter().any(|spec| match &spec.kind {
                FieldKind::Scalar { value, .. }
                | FieldKind::RepeatedScalar { value, .. }
                | FieldKind::Map { value, .. } => value.sources().any(wanted),
                FieldKind::Message(fields) | FieldKind::Repeated { fields, .. } => {
                    walk(fields, wanted)
                }
            })
        }
        walk(&self.request, wanted)
            || self
                .follow_up
                .as_deref()
                .is_some_and(|follow_up| walk(follow_up, wanted))
    }

    /// Whether any request field iterates a message's images or content blocks.
    pub(crate) fn iterates_content(&self) -> bool {
        fn walk(fields: &[FieldSpec]) -> bool {
            fields.iter().any(|spec| match &spec.kind {
                FieldKind::Repeated {
                    from: ListSource::Images | ListSource::Blocks,
                    ..
                } => true,
                FieldKind::Repeated { fields, .. } | FieldKind::Message(fields) => walk(fields),
                FieldKind::Scalar { .. }
                | FieldKind::RepeatedScalar { .. }
                | FieldKind::Map { .. } => false,
            })
        }
        walk(&self.request)
    }

    /// Whether any request field has a `default` or a `template`, or reads a clock format or the
    /// session UUID, or a dynamic header uses one of those.
    pub(crate) fn uses_body_values(&self) -> bool {
        fn walk(fields: &[FieldSpec]) -> bool {
            fields.iter().any(|spec| match &spec.kind {
                FieldKind::Scalar { value, .. }
                | FieldKind::RepeatedScalar { value, .. }
                | FieldKind::Map { value, .. } => matches!(
                    value,
                    ValueSource::Template { .. }
                        | ValueSource::From {
                            default: Some(_),
                            ..
                        }
                ),
                FieldKind::Message(fields) | FieldKind::Repeated { fields, .. } => walk(fields),
            })
        }
        walk(&self.request)
            || self.reads(|source| {
                matches!(
                    source,
                    Source::TimestampSeconds | Source::TimestampIso8601 | Source::SessionUuid
                )
            })
            || self.dynamic_headers.iter().any(|(_, template)| {
                [
                    "{{timestampMillis}}",
                    "{{timestampIso8601}}",
                    "{{sessionUuid}}",
                ]
                .iter()
                .any(|placeholder| template.contains(placeholder))
            })
    }
}

impl ValueSource {
    /// The sources this value reads.
    fn sources(&self) -> impl Iterator<Item = Source> + '_ {
        let (from, pieces): (Option<Source>, &[TemplatePiece]) = match self {
            ValueSource::Constant(_) => (None, &[]),
            ValueSource::From { source, .. } => (Some(*source), &[]),
            ValueSource::Template { pieces, .. } => (None, pieces),
        };
        from.into_iter()
            .chain(pieces.iter().filter_map(|piece| match piece {
                TemplatePiece::Item(source) | TemplatePiece::Request(source) => Some(*source),
                TemplatePiece::Literal(_) | TemplatePiece::Header(_) => None,
            }))
    }
}
