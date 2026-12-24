//! A server's built-in result transforms (`resultTransforms` in its
//! `mcpServers` entry): an ordered list applied to each `tools/call` result
//! before the kernel returns it, unless the call asked for the raw result.
//! Each is a pure function on the result as `call_tool` shapes it
//! (structured content, else the text, else the content blocks).

use serde_json::{Map, Value};

use super::{Failure, FailureKind};

/// The built-ins as a configuration spells them, for the error that names
/// the valid ones.
const BUILT_INS: &str =
    r#""parse-json", "html-to-markdown", {"pick": "/json/pointer"} and {"maxChars": N}"#;

/// One built-in transform.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Transform {
    /// A text result that parses as JSON becomes that JSON value.
    ParseJson,
    /// A text result that is HTML becomes Markdown (`web-read`'s renderer).
    HtmlToMarkdown,
    /// The value at a JSON pointer; its absence is an error.
    Pick(String),
    /// A text result longer than this many characters is cut, with a marker
    /// saying how much was cut.
    MaxChars(usize),
}

impl Transform {
    /// The transform as its configuration spells it.
    fn label(&self) -> String {
        match self {
            Transform::ParseJson => "\"parse-json\"".to_string(),
            Transform::HtmlToMarkdown => "\"html-to-markdown\"".to_string(),
            Transform::Pick(pointer) => format!("{{\"pick\": {pointer:?}}}"),
            Transform::MaxChars(limit) => format!("{{\"maxChars\": {limit}}}"),
        }
    }
}

/// The transforms `server`'s configuration lists, in order; none when it
/// lists none.
///
/// # Errors
///
/// `resultTransforms` is not a list, or an entry is not one of the
/// built-ins (the error names them).
pub(super) fn configured(
    server: &str,
    config: &Map<String, Value>,
) -> Result<Vec<Transform>, Failure> {
    let invalid = |reason: String| {
        Failure::new(
            FailureKind::Invalid,
            format!(
                "MCP server '{server}' resultTransforms: {reason}; the built-ins are {BUILT_INS}"
            ),
        )
    };
    let entries = match config.get("resultTransforms") {
        None | Some(Value::Null) => return Ok(Vec::new()),
        Some(Value::Array(entries)) => entries,
        Some(Value::Bool(_) | Value::Number(_) | Value::String(_) | Value::Object(_)) => {
            return Err(invalid("must be a list".to_string()));
        }
    };
    entries
        .iter()
        .map(|entry| match entry {
            Value::String(name) if name == "parse-json" => Ok(Transform::ParseJson),
            Value::String(name) if name == "html-to-markdown" => Ok(Transform::HtmlToMarkdown),
            Value::Object(spec) if spec.len() == 1 => match spec.iter().next() {
                Some((key, Value::String(pointer)))
                    if key == "pick" && (pointer.is_empty() || pointer.starts_with('/')) =>
                {
                    Ok(Transform::Pick(pointer.clone()))
                }
                Some((key, limit)) if key == "maxChars" => limit
                    .as_u64()
                    .filter(|limit| *limit > 0)
                    .and_then(|limit| usize::try_from(limit).ok())
                    .map(Transform::MaxChars)
                    .ok_or_else(|| invalid("maxChars must be a positive integer".to_string())),
                Some(_) | None => Err(invalid(format!("unknown transform {entry}"))),
            },
            Value::Null
            | Value::Bool(_)
            | Value::Number(_)
            | Value::String(_)
            | Value::Array(_)
            | Value::Object(_) => Err(invalid(format!("unknown transform {entry}"))),
        })
        .collect()
}

/// `value` after each of `transforms` in turn.
///
/// # Errors
///
/// A transform failed: the error names the transform and why.
pub(super) fn apply(transforms: &[Transform], mut value: Value) -> Result<Value, String> {
    for transform in transforms {
        value = match (transform, value) {
            (Transform::ParseJson, Value::String(text)) => {
                serde_json::from_str(&text).unwrap_or(Value::String(text))
            }
            (Transform::HtmlToMarkdown, Value::String(text)) => {
                let trimmed = text.trim();
                if trimmed.starts_with('<') && trimmed.ends_with('>') {
                    let base = url::Url::parse("about:blank").expect("a valid URL");
                    Value::String(crate::web_read::render_page(trimmed, &base).markdown)
                } else {
                    Value::String(text)
                }
            }
            (Transform::Pick(pointer), mut picked) => picked
                .pointer_mut(pointer)
                .map(Value::take)
                .ok_or_else(|| format!("{} found no value at {pointer:?}", transform.label()))?,
            (Transform::MaxChars(limit), Value::String(text)) => {
                match text.char_indices().nth(*limit) {
                    Some((end, _)) => {
                        let cut = text[end..].chars().count();
                        Value::String(format!(
                            "{}\n[{cut} more characters cut by {}]",
                            &text[..end],
                            transform.label()
                        ))
                    }
                    None => Value::String(text),
                }
            }
            (
                Transform::ParseJson | Transform::HtmlToMarkdown | Transform::MaxChars(_),
                other @ (Value::Null
                | Value::Bool(_)
                | Value::Number(_)
                | Value::Array(_)
                | Value::Object(_)),
            ) => other,
        };
    }
    Ok(value)
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    #[test]
    fn each_built_in_reshapes_the_result_and_a_bad_spec_or_pointer_is_an_error() {
        let config = |transforms: Value| {
            json!({ "resultTransforms": transforms })
                .as_object()
                .unwrap()
                .clone()
        };
        let pipeline = configured(
            "files",
            &config(json!(["parse-json", {"pick": "/page"}, "html-to-markdown", {"maxChars": 22}])),
        )
        .unwrap();
        let runs = [
            apply(
                &pipeline,
                json!(r#"{"page": "<h1>Title</h1><p>Some <b>bold</b> text</p>"}"#),
            ),
            apply(&pipeline, json!({"page": "short"})),
            apply(&pipeline, json!(r#"{"other": 1}"#)),
            apply(&[Transform::ParseJson], json!("not json")),
        ];
        assert_eq!(
            runs,
            [
                Ok(json!(
                    "# Title\n\nSome **bold**\n[5 more characters cut by {\"maxChars\": 22}]"
                )),
                Ok(json!("short")),
                Err(r#"{"pick": "/page"} found no value at "/page""#.to_string()),
                Ok(json!("not json")),
            ]
        );
        assert_eq!(
            configured("files", &config(json!(["parse-json", "to-yaml"]))),
            Err(Failure::new(
                FailureKind::Invalid,
                format!(
                    "MCP server 'files' resultTransforms: unknown transform \"to-yaml\"; the built-ins are {BUILT_INS}"
                ),
            ))
        );
    }
}
