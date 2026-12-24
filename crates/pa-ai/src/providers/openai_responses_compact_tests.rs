//! `OpenAI` standalone compaction against a loopback server, with fixtures built from the
//! reference's request and response shapes
//! (<https://developers.openai.com/api/reference/resources/responses/methods/compact>).

use serde_json::{json, Map, Value};

use super::{compact, support};
use crate::native_compaction::test_server::{serve, Reply};
use crate::native_compaction::{
    NativeCompaction, NativeCompactionFormat, NativeCompactionRequest, NativeSummary,
};
use crate::providers::openai_responses_shared::{
    convert_responses_messages, ConvertResponsesMessagesOptions, OPENAI_TOOL_CALL_PROVIDERS,
};
use crate::types::{
    Context, Message, Model, SimpleStreamOptions, StreamOptions, UserMessage, UserMessageContent,
};

/// The reference's `response.compaction` shape: retained items plus a compaction item.
fn compacted_output() -> Value {
    json!([
        {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "Plan the recipe app."}]},
        {"type": "compaction", "id": "cmp_1", "encrypted_content": "gAAAAABopaque"},
    ])
}

fn compact_reply() -> Value {
    json!({
        "id": "resp_1",
        "created_at": 1_765_000_000,
        "object": "response.compaction",
        "output": compacted_output(),
        "usage": {
            "input_tokens": 1200,
            "input_tokens_details": {"cached_tokens": 200},
            "output_tokens": 300,
            "output_tokens_details": {"reasoning_tokens": 0},
            "total_tokens": 1500,
        },
    })
}

fn model(id: &str, provider: &str, base_url: &str) -> Model {
    serde_json::from_value(json!({
        "id": id, "name": id, "api": "openai-responses", "provider": provider,
        "baseUrl": base_url, "reasoning": true, "input": ["text"],
        "cost": {"input": 1.25, "output": 10, "cacheRead": 0.125, "cacheWrite": 0},
        "contextWindow": 400_000, "maxTokens": 128_000,
    }))
    .unwrap()
}

fn user(text: &str) -> Message {
    Message::User(UserMessage {
        content: UserMessageContent::Text(text.to_string()),
        timestamp: 0,
        rest: Map::default(),
    })
}

fn summary_message(producer: &str) -> Message {
    let mut message = UserMessage {
        content: UserMessageContent::Text("<summary>our readable summary</summary>".into()),
        timestamp: 0,
        rest: Map::default(),
    };
    message.set_native_compaction(&NativeCompaction {
        format: NativeCompactionFormat::OpenaiResponsesCompact,
        provider: "openai".into(),
        api: "openai-responses".into(),
        model: producer.into(),
        payload: compacted_output(),
        companion: "## Files read\n- app.rs".into(),
    });
    Message::User(message)
}

#[test]
fn the_documented_families_on_openai_support_it_opaquely() {
    let gpt = model("gpt-5.5", "openai", "http://localhost");
    assert_eq!(
        support(&gpt).map(|support| (support.format, support.summary)),
        Some((
            NativeCompactionFormat::OpenaiResponsesCompact,
            NativeSummary::Opaque
        ))
    );
    assert!(support(&model("o3", "openai", "http://localhost")).is_some());
    assert_eq!(
        support(&model("gpt-4o", "openai", "http://localhost")),
        None
    );
    assert_eq!(
        support(&model("gpt-5.5", "opencode", "http://localhost")),
        None,
        "the endpoint is documented for OpenAI's API only"
    );
}

/// (c) The compact request carries the conversation as `input` and the system prompt as
/// `instructions`; the `output` items come back unpruned as the payload, the usage priced.
#[tokio::test]
async fn a_compact_request_sends_the_conversation_and_keeps_the_output_items() {
    let (base_url, captured) = serve(vec![Reply::json(200, &compact_reply())]).await;
    let model = model("gpt-5.5", "openai", &base_url);
    let context = Context {
        system_prompt: Some("You are a coding agent.".into()),
        messages: vec![user("Plan the recipe app.")],
        tools: None,
    };
    let output = compact(
        &model,
        &context,
        NativeCompactionRequest {
            instructions: Some("ignored: the endpoint takes no summary prompt".into()),
            options: SimpleStreamOptions::from_base(StreamOptions {
                api_key: Some("sk-test".into()),
                session_id: Some("session-1".into()),
                ..Default::default()
            }),
        },
    )
    .await
    .unwrap();
    let sent = captured.lock().unwrap()[0].clone();
    assert_eq!(sent.request_line(), "POST /responses/compact HTTP/1.1");
    assert_eq!(sent.header("authorization"), vec!["Bearer sk-test"]);
    assert_eq!(
        sent.body,
        json!({
            "model": "gpt-5.5",
            "input": [{"role": "user", "content": [{"type": "input_text", "text": "Plan the recipe app."}]}],
            "instructions": "You are a coding agent.",
            "prompt_cache_key": "session-1",
        })
    );
    assert_eq!(output.compaction.payload, compacted_output());
    assert_eq!(output.summary, None, "the items are opaque");
    assert_eq!(
        (
            output.usage.input,
            output.usage.cache_read,
            output.usage.output
        ),
        (1000, 200, 300)
    );
}

/// A reply without a compaction item, or an error, is a failure.
#[tokio::test]
async fn a_reply_without_a_compaction_item_fails() {
    for reply in [
        Reply::json(
            200,
            &json!({"object": "response.compaction", "output": [], "usage": {}}),
        ),
        Reply::json(400, &json!({"error": {"message": "bad input"}})),
    ] {
        let (base_url, _captured) = serve(vec![reply]).await;
        let outcome = compact(
            &model("gpt-5.5", "openai", &base_url),
            &Context {
                system_prompt: None,
                messages: vec![user("hi")],
                tools: None,
            },
            NativeCompactionRequest {
                instructions: None,
                options: SimpleStreamOptions::from_base(StreamOptions {
                    api_key: Some("sk-test".into()),
                    ..Default::default()
                }),
            },
        )
        .await;
        assert!(outcome.is_err(), "{outcome:?}");
    }
}

/// (c) A later Responses request replays the output items, unpruned, as the head of `input`
/// (after the system prompt), then the harness text; (d) another model reads the readable
/// summary instead.
#[test]
fn later_input_starts_with_the_output_items() {
    let context = Context {
        system_prompt: Some("system".into()),
        messages: vec![
            summary_message("gpt-5.5"),
            user("Now the Ingredient fields."),
        ],
        tools: None,
    };
    let input = convert_responses_messages(
        &model("gpt-5.5", "openai", "http://localhost"),
        &context,
        &OPENAI_TOOL_CALL_PROVIDERS,
        ConvertResponsesMessagesOptions::include_system_prompt(),
    );
    let items = compacted_output();
    let items = items.as_array().unwrap();
    assert_eq!(input[0]["content"], json!("system"));
    assert_eq!(&input[1..3], items.as_slice());
    assert_eq!(
        input[3]["content"][0]["text"],
        json!("## Files read\n- app.rs")
    );
    assert_eq!(input.len(), 5);
    assert!(!json!(input).to_string().contains("our readable summary"));

    let other = convert_responses_messages(
        &model("gpt-5.6", "openai", "http://localhost"),
        &context,
        &OPENAI_TOOL_CALL_PROVIDERS,
        ConvertResponsesMessagesOptions::include_system_prompt(),
    );
    assert!(json!(other).to_string().contains("our readable summary"));
    assert!(!json!(other).to_string().contains("gAAAAABopaque"));
}
