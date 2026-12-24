//! The request message: the descriptor's field list ([`FieldSpec`]) filled from the
//! conversation. Each field list is read against one item (the request, a message, a tool call,
//! a tool), and a field whose source has no value on its item (a user message's `toolCallId`) is
//! left out, as protobuf leaves out an unset field, unless the field has a `default`. A generated
//! source (`uuid`, `uuidPerItem`, the clock formats) always has a value: it comes from the
//! request's one clock reading and its random source, both captured once per request by the
//! caller. A `template` field's text substitutes its placeholders and nothing else.

use std::cell::OnceCell;

use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use rand::RngCore;
use serde_json::Value;

use super::derived;
use super::descriptor::{
    FieldKind, FieldSpec, ListSource, ScalarType, Source, TemplatePiece, ValueSource,
};
use super::generated::{iso8601, session_uuid, uuid_v4};
use super::wire;
use crate::providers::transform_messages::transform_messages_with_normalizer;
use crate::types::{
    AssistantContent, Context, Message, Model, Tool, ToolCall, ToolResultMessage,
    UserMessageContent as UserContent, UserOrToolContent as UserContentBlock,
};

/// The request-level values the root field list reads.
pub(crate) struct RequestValues<'a> {
    pub model_id: &'a str,
    pub system_prompt: Option<&'a str>,
    pub session_id: Option<&'a str>,
    pub max_tokens: Option<u64>,
    pub reasoning: Option<&'static str>,
    pub messages: &'a [Message],
    pub tools: &'a [Tool],
    /// The request's one clock reading, in unix milliseconds: every clock source writes this
    /// instant.
    pub now_ms: u64,
    /// The request's API key, for a template's key digest (`None`: such a template has no
    /// value).
    pub api_key: Option<&'a str>,
    /// The client version a template's `{{clientVersion}}` writes.
    pub client_version: &'a str,
}

/// The conversation as the transport sends it: unanswered tool calls answered, errored turns
/// and unsupported images dropped (the shared transform every provider applies).
pub(crate) fn conversation(model: &Model, context: &Context) -> Vec<Message> {
    transform_messages_with_normalizer(&context.messages, model, &|_, _, _| None)
}

#[derive(Clone, Copy)]
enum Item<'a> {
    Request(&'a RequestValues<'a>),
    Message(&'a Message),
    ToolCall(&'a ToolCall),
    Tool(&'a Tool),
    /// An image: its base64 data and mime type.
    Image {
        data: &'a str,
        mime: &'a str,
    },
    Block(Block<'a>),
}

/// One content block of a message, in order: a user's text and images, an assistant's
/// thinking, text and tool calls, a tool result (then its images).
#[derive(Clone, Copy)]
enum Block<'a> {
    Text(&'a str),
    Thinking(&'a str),
    Image { data: &'a str, mime: &'a str },
    ToolCall(&'a ToolCall),
    ToolResult(&'a ToolResultMessage),
}

impl Block<'_> {
    fn kind(self) -> &'static str {
        match self {
            Block::Text(_) => "text",
            Block::Thinking(_) => "thinking",
            Block::Image { .. } => "image",
            Block::ToolCall(_) => "toolCall",
            Block::ToolResult(_) => "toolResult",
        }
    }
}

/// An item being encoded, the request it belongs to (a template reads request sources at any
/// depth), and its `uuidPerItem` id, drawn the first time one of its fields reads it and shared
/// by the rest (a nested `message` field reads the same item).
struct Entry<'a> {
    item: Item<'a>,
    request: &'a RequestValues<'a>,
    id: OnceCell<String>,
}

impl<'a> Entry<'a> {
    fn new(item: Item<'a>, request: &'a RequestValues<'a>) -> Self {
        Self {
            item,
            request,
            id: OnceCell::new(),
        }
    }
}

#[derive(Clone)]
enum Resolved {
    Text(String),
    Number(u64),
    /// A negative constant (only a constant is ever negative).
    Signed(i64),
    /// A constant with a fraction or exponent.
    Float(f64),
    Flag(bool),
    Json(Value),
    /// Binary data as base64 text (an image's): its bytes in a `bytes` field, the text in a
    /// `string` field.
    Binary(String),
}

impl Resolved {
    fn constant(value: &Value) -> Self {
        match value {
            Value::String(text) => Resolved::Text(text.clone()),
            Value::Bool(flag) => Resolved::Flag(*flag),
            Value::Number(number) => number.as_u64().map_or_else(
                || {
                    number.as_i64().map_or_else(
                        || Resolved::Float(number.as_f64().unwrap_or_default()),
                        Resolved::Signed,
                    )
                },
                Resolved::Number,
            ),
            Value::Null | Value::Array(_) | Value::Object(_) => Resolved::Json(value.clone()),
        }
    }

    fn signed(&self) -> Option<i64> {
        match self {
            Resolved::Number(number) => i64::try_from(*number).ok(),
            Resolved::Signed(number) => Some(*number),
            Resolved::Text(_)
            | Resolved::Float(_)
            | Resolved::Flag(_)
            | Resolved::Json(_)
            | Resolved::Binary(_) => None,
        }
    }

    fn float(&self) -> Option<f64> {
        match self {
            Resolved::Number(number) => serde_json::Number::from(*number).as_f64(),
            Resolved::Signed(number) => serde_json::Number::from(*number).as_f64(),
            Resolved::Float(number) => Some(*number),
            Resolved::Text(_) | Resolved::Flag(_) | Resolved::Json(_) | Resolved::Binary(_) => None,
        }
    }
}

/// One encoded value, before its tag: what protobuf writes for a scalar of its type.
enum Raw {
    Varint(u64),
    I32([u8; 4]),
    I64([u8; 8]),
    Len(Vec<u8>),
}

impl Raw {
    /// `resolved` written as `ty`; `None` when it does not fit (a number out of the type's
    /// range, a value of another kind).
    fn of(ty: ScalarType, resolved: Resolved) -> Option<Raw> {
        Some(match (ty, resolved) {
            (ScalarType::String | ScalarType::Bytes, Resolved::Text(text)) => {
                Raw::Len(text.into_bytes())
            }
            (ScalarType::String, Resolved::Json(value)) => Raw::Len(value.to_string().into_bytes()),
            (ScalarType::String, Resolved::Binary(base64)) => Raw::Len(base64.into_bytes()),
            (ScalarType::Bytes, Resolved::Binary(base64)) => {
                Raw::Len(STANDARD.decode(base64).ok()?)
            }
            // Only a timestamp source reaches a `string` field as a number (the descriptor's check).
            (ScalarType::String, Resolved::Number(number)) => {
                Raw::Len(number.to_string().into_bytes())
            }
            (ScalarType::Bool, Resolved::Flag(flag)) => Raw::Varint(u64::from(flag)),
            (ScalarType::Varint, Resolved::Number(number)) => Raw::Varint(number),
            (ScalarType::Json, Resolved::Json(Value::Object(object))) => {
                Raw::Len(wire::encode_struct(&object))
            }
            (ScalarType::Fixed32, Resolved::Number(number)) => {
                Raw::I32(u32::try_from(number).ok()?.to_le_bytes())
            }
            (ScalarType::Fixed64, Resolved::Number(number)) => Raw::I64(number.to_le_bytes()),
            (ScalarType::Sfixed32, resolved) => {
                Raw::I32(i32::try_from(resolved.signed()?).ok()?.to_le_bytes())
            }
            (ScalarType::Sfixed64, resolved) => Raw::I64(resolved.signed()?.to_le_bytes()),
            (ScalarType::Sint32, resolved) => Raw::Varint(wire::zigzag(i64::from(
                i32::try_from(resolved.signed()?).ok()?,
            ))),
            (ScalarType::Sint64, resolved) => Raw::Varint(wire::zigzag(resolved.signed()?)),
            (ScalarType::Float, resolved) => {
                #[expect(
                    clippy::cast_possible_truncation,
                    reason = "a float field holds an f32, as protobuf's float does"
                )]
                let narrow = resolved.float()? as f32;
                Raw::I32(narrow.to_le_bytes())
            }
            (ScalarType::Double, resolved) => Raw::I64(resolved.float()?.to_le_bytes()),
            (
                ScalarType::String
                | ScalarType::Bytes
                | ScalarType::Bool
                | ScalarType::Varint
                | ScalarType::Json
                | ScalarType::Fixed32
                | ScalarType::Fixed64,
                Resolved::Text(_)
                | Resolved::Number(_)
                | Resolved::Signed(_)
                | Resolved::Float(_)
                | Resolved::Flag(_)
                | Resolved::Json(_)
                | Resolved::Binary(_),
            ) => return None,
        })
    }

    /// The value with its tag, as one field.
    fn put(self, out: &mut Vec<u8>, field: u32) {
        match self {
            Raw::Varint(number) => wire::put_varint_field(out, field, number),
            Raw::I32(bytes) => wire::put_fixed32_field(out, field, bytes),
            Raw::I64(bytes) => wire::put_fixed64_field(out, field, bytes),
            Raw::Len(bytes) => wire::put_len_field(out, field, &bytes),
        }
    }

    /// The value without a tag, as one item of a packed run (only numbers and bools are packed).
    fn put_packed(self, out: &mut Vec<u8>) {
        match self {
            Raw::Varint(number) => wire::put_varint(out, number),
            Raw::I32(bytes) => out.extend_from_slice(&bytes),
            Raw::I64(bytes) => out.extend_from_slice(&bytes),
            Raw::Len(bytes) => out.extend_from_slice(&bytes),
        }
    }
}

fn joined_text(blocks: &[UserContentBlock]) -> String {
    blocks
        .iter()
        .filter_map(|block| match block {
            UserContentBlock::Text(text) => Some(text.text.as_str()),
            UserContentBlock::Image(_) | UserContentBlock::Raw(_) => None,
        })
        .collect::<Vec<_>>()
        .join("\n")
}

#[expect(
    clippy::too_many_lines,
    reason = "one arm per source and the item it is read on"
)]
fn resolve(source: Source, entry: &Entry<'_>, rng: &mut dyn RngCore) -> Option<Resolved> {
    let text = |value: &str| Some(Resolved::Text(value.to_string()));
    match (source, entry.item) {
        (Source::ModelId, Item::Request(values)) => text(values.model_id),
        (Source::SystemPrompt, Item::Request(values)) => values.system_prompt.and_then(text),
        (Source::SessionId, Item::Request(values)) => values.session_id.and_then(text),
        (Source::MaxTokens, Item::Request(values)) => values.max_tokens.map(Resolved::Number),
        (Source::Reasoning, Item::Request(values)) => values.reasoning.and_then(text),
        (Source::Role, Item::Message(message)) => text(match message {
            Message::User(_) => "user",
            Message::Assistant(_) => "assistant",
            Message::ToolResult(_) => "toolResult",
        }),
        (Source::Text, Item::Message(message)) => Some(Resolved::Text(match message {
            Message::User(user) => user.content.text(),
            Message::Assistant(assistant) => assistant
                .content
                .iter()
                .filter_map(|block| match block {
                    AssistantContent::Text(text) => Some(text.text.as_str()),
                    AssistantContent::Thinking(_) | AssistantContent::ToolCall(_) => None,
                })
                .collect(),
            Message::ToolResult(result) => joined_text(&result.content),
        })),
        (Source::Thinking, Item::Message(Message::Assistant(assistant))) => {
            let thinking: String = assistant
                .content
                .iter()
                .filter_map(|block| match block {
                    AssistantContent::Thinking(thinking) => Some(thinking.thinking.as_str()),
                    AssistantContent::Text(_) | AssistantContent::ToolCall(_) => None,
                })
                .collect();
            (!thinking.is_empty()).then_some(Resolved::Text(thinking))
        }
        (Source::ToolCallId, Item::Message(Message::ToolResult(result))) => {
            text(&result.tool_call_id)
        }
        (Source::ToolName, Item::Message(Message::ToolResult(result)))
        | (Source::BlockName, Item::Block(Block::ToolResult(result))) => text(&result.tool_name),
        (
            Source::IsError,
            Item::Message(Message::ToolResult(result)) | Item::Block(Block::ToolResult(result)),
        ) => Some(Resolved::Flag(result.is_error)),
        (Source::CallId, Item::ToolCall(call))
        | (Source::BlockId, Item::Block(Block::ToolCall(call))) => text(&call.id),
        (Source::CallName, Item::ToolCall(call))
        | (Source::BlockName, Item::Block(Block::ToolCall(call))) => text(&call.name),
        (Source::CallArguments, Item::ToolCall(call))
        | (Source::BlockArguments, Item::Block(Block::ToolCall(call))) => {
            Some(Resolved::Json(Value::Object(call.arguments.clone())))
        }
        (Source::ToolDefName, Item::Tool(tool)) => text(&tool.name),
        (Source::ToolDescription, Item::Tool(tool)) => text(&tool.description),
        (Source::ToolParameters, Item::Tool(tool)) => Some(Resolved::Json(tool.parameters.clone())),
        (Source::Uuid, Item::Request(_)) => Some(Resolved::Text(uuid_v4(rng))),
        (
            Source::UuidPerItem,
            Item::Message(_)
            | Item::ToolCall(_)
            | Item::Tool(_)
            | Item::Image { .. }
            | Item::Block(_),
        ) => Some(Resolved::Text(
            entry.id.get_or_init(|| uuid_v4(rng)).clone(),
        )),
        // Written as decimal text in a `string` field and as the number in a `varint` field.
        (Source::TimestampMillis, Item::Request(values)) => Some(Resolved::Number(values.now_ms)),
        (Source::TimestampSeconds, Item::Request(values)) => {
            Some(Resolved::Number(values.now_ms / 1000))
        }
        (Source::TimestampIso8601, Item::Request(values)) => {
            Some(Resolved::Text(iso8601(values.now_ms)))
        }
        (Source::SessionUuid, Item::Request(values)) => {
            session_uuid(values.session_id).map(Resolved::Text)
        }
        (Source::Kind, Item::Block(block)) => text(block.kind()),
        (Source::BlockText, Item::Block(Block::Text(value)))
        | (Source::Thinking, Item::Block(Block::Thinking(value))) => text(value),
        (Source::BlockText, Item::Block(Block::ToolResult(result))) => {
            Some(Resolved::Text(joined_text(&result.content)))
        }
        (Source::MimeType, Item::Image { mime, .. } | Item::Block(Block::Image { mime, .. })) => {
            text(mime)
        }
        (Source::Data, Item::Image { data, .. } | Item::Block(Block::Image { data, .. })) => {
            Some(Resolved::Binary(data.to_string()))
        }
        (Source::BlockId, Item::Block(Block::ToolResult(result))) => text(&result.tool_call_id),
        // A source read on an item it does not describe (a user message's thinking) has no
        // value; the descriptor's scopes keep every other pairing out at load.
        (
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
            | Source::Uuid
            | Source::UuidPerItem
            | Source::TimestampMillis
            | Source::TimestampSeconds
            | Source::TimestampIso8601
            | Source::SessionUuid
            | Source::Kind
            | Source::MimeType
            | Source::Data
            | Source::BlockText
            | Source::BlockId
            | Source::BlockName
            | Source::BlockArguments,
            Item::Request(_)
            | Item::Message(_)
            | Item::ToolCall(_)
            | Item::Tool(_)
            | Item::Image { .. }
            | Item::Block(_),
        ) => None,
    }
}

fn list_items(from: ListSource, item: Item<'_>) -> Vec<Item<'_>> {
    match (from, item) {
        (ListSource::Messages, Item::Request(values)) => {
            values.messages.iter().map(Item::Message).collect()
        }
        (ListSource::Tools, Item::Request(values)) => values.tools.iter().map(Item::Tool).collect(),
        (ListSource::ToolCalls, Item::Message(Message::Assistant(assistant))) => assistant
            .content
            .iter()
            .filter_map(|block| match block {
                AssistantContent::ToolCall(call) => Some(Item::ToolCall(call)),
                AssistantContent::Text(_) | AssistantContent::Thinking(_) => None,
            })
            .collect(),
        (ListSource::Images, Item::Message(message)) => match message {
            Message::User(user) => match &user.content {
                UserContent::Text(_) => Vec::new(),
                UserContent::Blocks(blocks) => images(blocks)
                    .map(|(data, mime)| Item::Image { data, mime })
                    .collect(),
            },
            Message::ToolResult(result) => images(&result.content)
                .map(|(data, mime)| Item::Image { data, mime })
                .collect(),
            Message::Assistant(_) => Vec::new(),
        },
        (ListSource::Blocks, Item::Message(message)) => match message {
            Message::User(user) => match &user.content {
                UserContent::Text(text) => vec![Item::Block(Block::Text(text))],
                UserContent::Blocks(blocks) => blocks
                    .iter()
                    .filter_map(|block| match block {
                        UserContentBlock::Text(text) => Some(Item::Block(Block::Text(&text.text))),
                        UserContentBlock::Image(_) | UserContentBlock::Raw(_) => block
                            .image()
                            .map(|(data, mime)| Item::Block(Block::Image { data, mime })),
                    })
                    .collect(),
            },
            Message::Assistant(assistant) => assistant
                .content
                .iter()
                .map(|block| {
                    Item::Block(match block {
                        AssistantContent::Text(text) => Block::Text(&text.text),
                        AssistantContent::Thinking(thinking) => Block::Thinking(&thinking.thinking),
                        AssistantContent::ToolCall(call) => Block::ToolCall(call),
                    })
                })
                .collect(),
            Message::ToolResult(result) => std::iter::once(Item::Block(Block::ToolResult(result)))
                .chain(
                    images(&result.content)
                        .map(|(data, mime)| Item::Block(Block::Image { data, mime })),
                )
                .collect(),
        },
        (
            ListSource::Messages
            | ListSource::Tools
            | ListSource::ToolCalls
            | ListSource::Images
            | ListSource::Blocks,
            Item::Request(_)
            | Item::Message(_)
            | Item::ToolCall(_)
            | Item::Tool(_)
            | Item::Image { .. }
            | Item::Block(_),
        ) => Vec::new(),
    }
}

/// The images among content blocks, in order (an un-modeled block that carries image data
/// counts).
fn images(blocks: &[UserContentBlock]) -> impl Iterator<Item = (&str, &str)> {
    blocks.iter().filter_map(UserContentBlock::image)
}

/// Encode the root field list against the request.
///
/// # Errors
///
/// A value the descriptor cannot write: a text source with no `map` entry for its value, or a
/// `json` field whose value is not an object. Each names the field.
pub(crate) fn encode(
    fields: &[FieldSpec],
    values: &RequestValues<'_>,
    rng: &mut dyn RngCore,
) -> Result<Vec<u8>, String> {
    let mut out = Vec::new();
    encode_fields(
        fields,
        &Entry::new(Item::Request(values), values),
        rng,
        &mut out,
    )?;
    Ok(out)
}

#[expect(
    clippy::too_many_lines,
    reason = "one dispatch over the field kinds, each writing its own wire shape"
)]
fn encode_fields(
    fields: &[FieldSpec],
    entry: &Entry<'_>,
    rng: &mut dyn RngCore,
    out: &mut Vec<u8>,
) -> Result<(), String> {
    // The `oneof` groups a field has been written for: a later member of one is skipped.
    let mut groups_set: Vec<&str> = Vec::new();
    for spec in fields {
        if let Some(group) = &spec.oneof {
            if groups_set.contains(&group.as_str()) {
                continue;
            }
        }
        let before = out.len();
        match &spec.kind {
            FieldKind::Scalar { ty, value } => {
                if let Some(resolved) = field_value(spec, value, entry, rng)? {
                    Raw::of(*ty, resolved)
                        .ok_or_else(|| misfit(spec))?
                        .put(out, spec.field);
                }
            }
            FieldKind::RepeatedScalar { ty, packed, value } => {
                let items = match field_value(spec, value, entry, rng)? {
                    Some(Resolved::Json(Value::Array(items))) => {
                        items.iter().map(Resolved::constant).collect()
                    }
                    Some(resolved) => vec![resolved],
                    None => Vec::new(),
                };
                let mut run = Vec::new();
                for item in items {
                    let raw = Raw::of(*ty, item).ok_or_else(|| misfit(spec))?;
                    if *packed {
                        raw.put_packed(&mut run);
                    } else {
                        raw.put(out, spec.field);
                    }
                }
                if !run.is_empty() {
                    wire::put_len_field(out, spec.field, &run);
                }
            }
            FieldKind::Map {
                key,
                value_ty,
                value,
            } => {
                let pairs = match field_value(spec, value, entry, rng)? {
                    Some(Resolved::Json(Value::Object(pairs))) => pairs,
                    Some(_) => return Err(misfit(spec)),
                    None => serde_json::Map::new(),
                };
                for (name, item) in &pairs {
                    // The descriptor's check allowed only string, bool and integer keys.
                    let key_value = match key {
                        ScalarType::String => Resolved::Text(name.clone()),
                        ScalarType::Bool => match name.as_str() {
                            "true" => Resolved::Flag(true),
                            "false" => Resolved::Flag(false),
                            _ => return Err(misfit(spec)),
                        },
                        ScalarType::Varint
                        | ScalarType::Fixed32
                        | ScalarType::Fixed64
                        | ScalarType::Sfixed32
                        | ScalarType::Sfixed64
                        | ScalarType::Sint32
                        | ScalarType::Sint64 => name
                            .parse::<u64>()
                            .map(Resolved::Number)
                            .or_else(|_| name.parse::<i64>().map(Resolved::Signed))
                            .map_err(|_| misfit(spec))?,
                        ScalarType::Bytes
                        | ScalarType::Json
                        | ScalarType::Float
                        | ScalarType::Double => return Err(misfit(spec)),
                    };
                    let mut body = Vec::new();
                    Raw::of(*key, key_value)
                        .ok_or_else(|| misfit(spec))?
                        .put(&mut body, 1);
                    Raw::of(*value_ty, Resolved::constant(item))
                        .ok_or_else(|| misfit(spec))?
                        .put(&mut body, 2);
                    wire::put_len_field(out, spec.field, &body);
                }
            }
            FieldKind::Message(nested) => {
                let mut body = Vec::new();
                encode_fields(nested, entry, rng, &mut body)?;
                wire::put_len_field(out, spec.field, &body);
            }
            FieldKind::Repeated { from, fields } => {
                for child in list_items(*from, entry.item) {
                    let mut body = Vec::new();
                    encode_fields(fields, &Entry::new(child, entry.request), rng, &mut body)?;
                    wire::put_len_field(out, spec.field, &body);
                }
            }
        }
        if let Some(group) = &spec.oneof {
            if out.len() > before {
                groups_set.push(group);
            }
        }
    }
    Ok(())
}

/// Encode the root field list against the request as JSON, protobuf's JSON mapping keyed by
/// each field's `name`: a nested message is an object, a repeated field an array (left out when
/// empty), a map an object, bytes base64 text, a `json` field its object, and every number a
/// JSON number. `oneof` and absent values behave as in the protobuf encoding.
///
/// # Errors
///
/// As [`encode`].
pub(crate) fn encode_json(
    fields: &[FieldSpec],
    values: &RequestValues<'_>,
    rng: &mut dyn RngCore,
) -> Result<Vec<u8>, String> {
    let object = json_fields(fields, &Entry::new(Item::Request(values), values), rng)?;
    Ok(Value::Object(object).to_string().into_bytes())
}

fn json_fields(
    fields: &[FieldSpec],
    entry: &Entry<'_>,
    rng: &mut dyn RngCore,
) -> Result<serde_json::Map<String, Value>, String> {
    let mut out = serde_json::Map::new();
    let mut groups_set: Vec<&str> = Vec::new();
    for spec in fields {
        if let Some(group) = &spec.oneof {
            if groups_set.contains(&group.as_str()) {
                continue;
            }
        }
        let value = match &spec.kind {
            FieldKind::Scalar { ty, value } => field_value(spec, value, entry, rng)?
                .map(|resolved| json_scalar(*ty, resolved).ok_or_else(|| misfit(spec)))
                .transpose()?,
            FieldKind::RepeatedScalar { ty, value, .. } => {
                let items: Vec<Resolved> = match field_value(spec, value, entry, rng)? {
                    Some(Resolved::Json(Value::Array(items))) => {
                        items.iter().map(Resolved::constant).collect()
                    }
                    Some(resolved) => vec![resolved],
                    None => Vec::new(),
                };
                let items = items
                    .into_iter()
                    .map(|item| json_scalar(*ty, item).ok_or_else(|| misfit(spec)))
                    .collect::<Result<Vec<Value>, String>>()?;
                (!items.is_empty()).then_some(Value::Array(items))
            }
            FieldKind::Map {
                value_ty, value, ..
            } => match field_value(spec, value, entry, rng)? {
                Some(Resolved::Json(Value::Object(pairs))) => Some(Value::Object(
                    pairs
                        .iter()
                        .map(|(name, item)| {
                            json_scalar(*value_ty, Resolved::constant(item))
                                .map(|item| (name.clone(), item))
                                .ok_or_else(|| misfit(spec))
                        })
                        .collect::<Result<_, String>>()?,
                )),
                Some(_) => return Err(misfit(spec)),
                None => None,
            },
            FieldKind::Message(nested) => Some(Value::Object(json_fields(nested, entry, rng)?)),
            FieldKind::Repeated { from, fields } => {
                let items = list_items(*from, entry.item)
                    .into_iter()
                    .map(|child| {
                        json_fields(fields, &Entry::new(child, entry.request), rng)
                            .map(Value::Object)
                    })
                    .collect::<Result<Vec<Value>, String>>()?;
                (!items.is_empty()).then_some(Value::Array(items))
            }
        };
        if let Some(value) = value {
            out.insert(spec.name.clone(), value);
            if let Some(group) = &spec.oneof {
                groups_set.push(group);
            }
        }
    }
    Ok(out)
}

/// One scalar in protobuf's JSON mapping; `None` when it does not fit its type (the protobuf
/// encoding's own check decides).
fn json_scalar(ty: ScalarType, resolved: Resolved) -> Option<Value> {
    Raw::of(ty, resolved.clone())?;
    Some(match resolved {
        Resolved::Text(text) if ty == ScalarType::Bytes => Value::String(STANDARD.encode(text)),
        Resolved::Text(text) | Resolved::Binary(text) => Value::String(text),
        Resolved::Number(number) if ty == ScalarType::String => Value::String(number.to_string()),
        Resolved::Number(number) => Value::from(number),
        Resolved::Signed(number) => Value::from(number),
        Resolved::Float(number) => Value::from(number),
        Resolved::Flag(flag) => Value::Bool(flag),
        Resolved::Json(value) if ty == ScalarType::String => Value::String(value.to_string()),
        Resolved::Json(value) => value,
    })
}

fn misfit(spec: &FieldSpec) -> String {
    format!(
        "compat.connect field \"{}\": its value does not fit its type",
        spec.name
    )
}

/// A body template's text: each placeholder's value as text (a number in decimal, a flag as
/// `true`/`false`, JSON as its text); `None` when any placeholder has no value on this item.
fn fill_template(
    pieces: &[TemplatePiece],
    entry: &Entry<'_>,
    rng: &mut dyn RngCore,
) -> Option<String> {
    let mut out = String::new();
    for piece in pieces {
        let resolved = match piece {
            TemplatePiece::Literal(text) => {
                out.push_str(text);
                continue;
            }
            TemplatePiece::Item(source) => resolve(*source, entry, rng)?,
            TemplatePiece::Request(source) => resolve(
                *source,
                &Entry::new(Item::Request(entry.request), entry.request),
                rng,
            )?,
            TemplatePiece::Header(placeholder) => {
                let values = entry.request;
                let filled = derived::fill_template(
                    placeholder,
                    &derived::HeaderValues {
                        session_id: values.session_id,
                        client_version: values.client_version,
                        model_id: values.model_id,
                        api_key: values.api_key,
                        now_ms: values.now_ms,
                        signing: None,
                    },
                    &OnceCell::new(),
                    rng,
                );
                if filled.is_empty() {
                    return None;
                }
                Resolved::Text(filled)
            }
        };
        match resolved {
            Resolved::Text(text) => out.push_str(&text),
            Resolved::Number(number) => out.push_str(&number.to_string()),
            Resolved::Signed(number) => out.push_str(&number.to_string()),
            Resolved::Float(number) => out.push_str(&number.to_string()),
            Resolved::Flag(flag) => out.push_str(if flag { "true" } else { "false" }),
            Resolved::Json(value) => out.push_str(&value.to_string()),
            Resolved::Binary(base64) => out.push_str(&base64),
        }
    }
    Some(out)
}

/// A field's value on its item: its constant, or its source's value (through its `map`);
/// `None` when the source has none, and the field is left out.
fn field_value(
    spec: &FieldSpec,
    value: &ValueSource,
    entry: &Entry<'_>,
    rng: &mut dyn RngCore,
) -> Result<Option<Resolved>, String> {
    Ok(Some(match value {
        ValueSource::Constant(constant) => Resolved::constant(constant),
        ValueSource::Template { pieces, default } => match fill_template(pieces, entry, rng) {
            Some(text) => Resolved::Text(text),
            None => return Ok(default.as_ref().map(Resolved::constant)),
        },
        ValueSource::From {
            source,
            map,
            default,
        } => {
            let Some(resolved) = resolve(*source, entry, rng) else {
                return Ok(default.as_ref().map(Resolved::constant));
            };
            match (map, resolved) {
                (Some(map), Resolved::Text(text)) => {
                    Resolved::Number(*map.get(&text).ok_or_else(|| {
                        format!(
                            "compat.connect field \"{}\": its \"map\" has no entry for \"{text}\"",
                            spec.name
                        )
                    })?)
                }
                (_, resolved) => resolved,
            }
        }
    }))
}
