//! The request message: the descriptor's field list ([`FieldSpec`]) filled from the
//! conversation. Each field list is read against one item (the request, a message, a tool call,
//! a tool), and a field whose source has no value on its item (a user message's `toolCallId`) is
//! left out, as protobuf leaves out an unset field. A generated source (`uuid`, `uuidPerItem`,
//! `timestampMillis`) always has a value: it comes from the request's one clock reading and its
//! random source, both captured once per request by the caller.

use std::cell::OnceCell;

use rand::RngCore;
use serde_json::Value;

use super::descriptor::{FieldKind, FieldSpec, ListSource, ScalarType, Source, ValueSource};
use super::generated::uuid_v4;
use super::wire;
use crate::providers::transform_messages::transform_messages_with_normalizer;
use crate::types::{
    AssistantContent, Context, Message, Model, Tool, ToolCall,
    UserOrToolContent as UserContentBlock,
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
    /// The request's one clock reading, in unix milliseconds: every `timestampMillis` field
    /// writes this instant.
    pub now_ms: u64,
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
}

/// An item being encoded and its `uuidPerItem` id, drawn the first time one of its fields
/// reads it and shared by the rest (a nested `message` field reads the same item).
struct Entry<'a> {
    item: Item<'a>,
    id: OnceCell<String>,
}

impl<'a> Entry<'a> {
    fn new(item: Item<'a>) -> Self {
        Self {
            item,
            id: OnceCell::new(),
        }
    }
}

enum Resolved {
    Text(String),
    Number(u64),
    Flag(bool),
    Json(Value),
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
        (Source::ToolName, Item::Message(Message::ToolResult(result))) => text(&result.tool_name),
        (Source::IsError, Item::Message(Message::ToolResult(result))) => {
            Some(Resolved::Flag(result.is_error))
        }
        (Source::CallId, Item::ToolCall(call)) => text(&call.id),
        (Source::CallName, Item::ToolCall(call)) => text(&call.name),
        (Source::CallArguments, Item::ToolCall(call)) => {
            Some(Resolved::Json(Value::Object(call.arguments.clone())))
        }
        (Source::ToolDefName, Item::Tool(tool)) => text(&tool.name),
        (Source::ToolDescription, Item::Tool(tool)) => text(&tool.description),
        (Source::ToolParameters, Item::Tool(tool)) => Some(Resolved::Json(tool.parameters.clone())),
        (Source::Uuid, Item::Request(_)) => Some(Resolved::Text(uuid_v4(rng))),
        (Source::UuidPerItem, Item::Message(_) | Item::ToolCall(_) | Item::Tool(_)) => Some(
            Resolved::Text(entry.id.get_or_init(|| uuid_v4(rng)).clone()),
        ),
        // Written as decimal text in a `string` field and as the number in a `varint` field.
        (Source::TimestampMillis, Item::Request(values)) => Some(Resolved::Number(values.now_ms)),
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
            | Source::TimestampMillis,
            Item::Request(_) | Item::Message(_) | Item::ToolCall(_) | Item::Tool(_),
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
        (
            ListSource::Messages | ListSource::Tools | ListSource::ToolCalls,
            Item::Request(_) | Item::Message(_) | Item::ToolCall(_) | Item::Tool(_),
        ) => Vec::new(),
    }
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
    encode_fields(fields, &Entry::new(Item::Request(values)), rng, &mut out)?;
    Ok(out)
}

fn encode_fields(
    fields: &[FieldSpec],
    entry: &Entry<'_>,
    rng: &mut dyn RngCore,
    out: &mut Vec<u8>,
) -> Result<(), String> {
    for spec in fields {
        match &spec.kind {
            FieldKind::Scalar { ty, value } => encode_scalar(spec, *ty, value, entry, rng, out)?,
            FieldKind::Message(nested) => {
                let mut body = Vec::new();
                encode_fields(nested, entry, rng, &mut body)?;
                wire::put_len_field(out, spec.field, &body);
            }
            FieldKind::Repeated { from, fields } => {
                for child in list_items(*from, entry.item) {
                    let mut body = Vec::new();
                    encode_fields(fields, &Entry::new(child), rng, &mut body)?;
                    wire::put_len_field(out, spec.field, &body);
                }
            }
        }
    }
    Ok(())
}

fn encode_scalar(
    spec: &FieldSpec,
    ty: ScalarType,
    value: &ValueSource,
    entry: &Entry<'_>,
    rng: &mut dyn RngCore,
    out: &mut Vec<u8>,
) -> Result<(), String> {
    let resolved = match value {
        ValueSource::Constant(constant) => match constant {
            Value::String(text) => Resolved::Text(text.clone()),
            Value::Bool(flag) => Resolved::Flag(*flag),
            Value::Number(number) => Resolved::Number(number.as_u64().unwrap_or_default()),
            Value::Null | Value::Array(_) | Value::Object(_) => Resolved::Json(constant.clone()),
        },
        ValueSource::From { source, map } => {
            let Some(resolved) = resolve(*source, entry, rng) else {
                return Ok(());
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
    };
    let field = spec.field;
    match (ty, resolved) {
        (ScalarType::String | ScalarType::Bytes, Resolved::Text(text)) => {
            wire::put_len_field(out, field, text.as_bytes());
        }
        (ScalarType::String, Resolved::Json(value)) => {
            wire::put_len_field(out, field, value.to_string().as_bytes());
        }
        // Only a timestamp source reaches a `string` field as a number (the descriptor's check).
        (ScalarType::String, Resolved::Number(number)) => {
            wire::put_len_field(out, field, number.to_string().as_bytes());
        }
        (ScalarType::Bool, Resolved::Flag(flag)) => {
            wire::put_varint_field(out, field, u64::from(flag));
        }
        (ScalarType::Varint, Resolved::Number(number)) => {
            wire::put_varint_field(out, field, number);
        }
        (ScalarType::Json, Resolved::Json(Value::Object(object))) => {
            wire::put_len_field(out, field, &wire::encode_struct(&object));
        }
        (
            ScalarType::String
            | ScalarType::Bytes
            | ScalarType::Bool
            | ScalarType::Varint
            | ScalarType::Json,
            Resolved::Text(_) | Resolved::Number(_) | Resolved::Flag(_) | Resolved::Json(_),
        ) => {
            return Err(format!(
                "compat.connect field \"{}\": its value does not fit its type",
                spec.name
            ))
        }
    }
    Ok(())
}
