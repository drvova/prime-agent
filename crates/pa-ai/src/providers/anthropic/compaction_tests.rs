//! Anthropic on-demand compaction against a loopback server, with request and reply fixtures
//! built from the documentation's example
//! (<https://platform.claude.com/docs/en/build-with-claude/compaction-on-demand>).

use serde_json::{json, Map, Value};

use super::{compact, replayed, support, COMPACTION_BETA};
use crate::native_compaction::test_server::{serve, Reply};
use crate::native_compaction::{
    NativeCompaction, NativeCompactionFormat, NativeCompactionRequest, NativeSummary,
};
use crate::types::{
    AssistantContent, AssistantMessage, Context, Message, Model, SimpleStreamOptions, StopReason,
    StreamOptions, TextContent, Usage, UserMessage, UserMessageContent,
};

/// The documentation's compaction block.
fn doc_block() -> Value {
    json!({
        "type": "compaction",
        "content": "Summary of the conversation: the user is designing the data model for a recipe app. The entities agreed so far are Recipe, Ingredient, Step, and RecipeIngredient, which holds the quantity and unit. The user then asked for field names for Recipe.",
        "signature": "EuYBCkQY...",
    })
}

/// The documentation's summary reply.
fn doc_reply() -> Value {
    json!({
        "id": "msg_013Zva2CMHLNnXjNJJKqJ2EF",
        "type": "message",
        "role": "assistant",
        "model": "claude-opus-5-5",
        "content": [doc_block()],
        "stop_reason": "compaction",
        "usage": {
            "input_tokens": 0,
            "output_tokens": 0,
            "iterations": [{"type": "compaction", "input_tokens": 144, "output_tokens": 276}],
        },
    })
}

/// A 200 reply with no compaction block, stopped for `stop_reason`.
fn no_summary(stop_reason: &str) -> Value {
    json!({
        "id": "msg_1", "type": "message", "role": "assistant", "model": "claude-opus-5-5",
        "content": [{"type": "text", "text": "I can't summarize that."}],
        "stop_reason": stop_reason,
        "usage": {"input_tokens": 10, "output_tokens": 5},
    })
}

fn model(id: &str, base_url: &str) -> Model {
    serde_json::from_value(json!({
        "id": id, "name": id, "api": "anthropic-messages", "provider": "anthropic",
        "baseUrl": base_url, "reasoning": false, "input": ["text"],
        "cost": {"input": 5, "output": 25, "cacheRead": 0.5, "cacheWrite": 6.25},
        "contextWindow": 200_000, "maxTokens": 32_000,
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

fn assistant(text: &str) -> Message {
    Message::Assistant(AssistantMessage {
        content: vec![AssistantContent::Text(TextContent {
            text: text.to_string(),
            text_signature: None,
            rest: Map::default(),
        })],
        api: "anthropic-messages".into(),
        provider: "anthropic".into(),
        model: "claude-opus-5-5".into(),
        response_model: None,
        response_id: None,
        diagnostics: None,
        usage: Usage::default(),
        stop_reason: StopReason::Stop,
        stop_reason_raw: None,
        error_message: None,
        timestamp: 0,
        rest: Map::default(),
    })
}

/// The documentation's conversation.
fn doc_context() -> Context {
    Context {
        system_prompt: None,
        messages: vec![
            user("I am building a recipe app. Help me name the main entities in the data model."),
            assistant("Start with Recipe, Ingredient, and Step. Add a RecipeIngredient entry that holds the quantity and unit for each ingredient in a recipe."),
            user("Good. Now suggest field names for Recipe."),
        ],
        tools: None,
    }
}

fn request(instructions: Option<&str>) -> NativeCompactionRequest {
    NativeCompactionRequest {
        instructions: instructions.map(str::to_string),
        options: SimpleStreamOptions::from_base(StreamOptions {
            api_key: Some("sk-ant-test".into()),
            max_tokens: Some(4096),
            ..Default::default()
        }),
    }
}

/// The compaction summary message a session sends after an on-demand compaction by `producer`.
fn summary_message(producer: &str) -> Message {
    let mut message = UserMessage {
        content: UserMessageContent::Text("<summary>the readable summary</summary>".into()),
        timestamp: 0,
        rest: Map::default(),
    };
    message.set_native_compaction(&NativeCompaction {
        format: NativeCompactionFormat::AnthropicCompaction,
        provider: "anthropic".into(),
        api: "anthropic-messages".into(),
        model: producer.into(),
        payload: doc_block(),
        companion: "## Files read\n- src/recipe.rs".into(),
    });
    Message::User(message)
}

#[test]
fn the_documented_models_on_anthropic_support_it_and_the_catalog_overrides() {
    let opus = model("claude-opus-5-5", "http://localhost");
    assert_eq!(
        support(&opus).map(|support| (support.format, support.summary)),
        Some((
            NativeCompactionFormat::AnthropicCompaction,
            NativeSummary::Readable
        ))
    );
    assert_eq!(
        support(&model("claude-haiku-4-5", "http://localhost")),
        None
    );
    let mut routed = model("claude-opus-5-5", "http://localhost");
    routed.provider = "openrouter".into();
    assert_eq!(
        support(&routed),
        None,
        "another provider's list is not documented"
    );
    let mut off = opus;
    off.compat = Some(serde_json::from_value(json!({"supportsNativeCompaction": false})).unwrap());
    assert_eq!(support(&off), None);
    routed.compat =
        Some(serde_json::from_value(json!({"supportsNativeCompaction": true})).unwrap());
    assert!(support(&routed).is_some());
}

/// (a) The summary request is the normal request plus `compaction: {type: "summarize"}` and the
/// beta, unstreamed; the block comes back as received and the usage from `usage.iterations`.
#[tokio::test]
async fn a_summary_request_asks_for_compaction_and_keeps_the_block() {
    let (base_url, captured) = serve(vec![Reply::json(200, &doc_reply())]).await;
    let model = model("claude-opus-5-5", &base_url);
    let output = compact(
        &model,
        &doc_context(),
        request(Some("Summarize the recipe work.")),
    )
    .await
    .unwrap();
    let requests = captured.lock().unwrap().clone();
    assert_eq!(requests.len(), 1);
    let sent = &requests[0];
    assert_eq!(sent.request_line(), "POST /v1/messages HTTP/1.1");
    assert!(
        sent.header("anthropic-beta")
            .iter()
            .any(|value| value.split(',').any(|beta| beta.trim() == COMPACTION_BETA)),
        "{}",
        sent.head
    );
    assert_eq!(
        sent.body["compaction"],
        json!({"type": "summarize", "instructions": "Summarize the recipe work."})
    );
    assert_eq!(sent.body["stream"], json!(false));
    assert_eq!(sent.body["model"], json!("claude-opus-5-5"));
    assert_eq!(sent.body["messages"].as_array().map(Vec::len), Some(3));
    assert_eq!(output.compaction.payload, doc_block());
    assert_eq!(
        (
            output.compaction.format,
            output.compaction.model.as_str(),
            output.compaction.companion.as_str()
        ),
        (
            NativeCompactionFormat::AnthropicCompaction,
            "claude-opus-5-5",
            ""
        )
    );
    assert_eq!(
        output.summary.as_deref(),
        doc_block()["content"].as_str(),
        "the block's content is the readable summary"
    );
    assert_eq!((output.usage.input, output.usage.output), (144, 276));
    assert!(output.usage.cost.total.as_f64() > 0.0);
}

/// What the documentation rejects on a summary request is taken out.
#[test]
fn the_summary_request_strips_what_the_documentation_rejects() {
    let mut params = json!({
        "model": "m", "stream": true, "messages": [],
        "stop_sequences": ["END"],
        "tool_choice": {"type": "any"},
        "context_management": {"edits": []},
        "output_config": {"effort": "low", "format": {"type": "json_schema"}, "task_budget": {"remaining": 5}},
    });
    super::summary_request_params(&mut params, None);
    assert_eq!(
        params,
        json!({
            "model": "m", "stream": false, "messages": [],
            "output_config": {"effort": "low"},
            "compaction": {"type": "summarize"},
        })
    );
    let mut auto = json!({"tool_choice": {"type": "auto"}});
    super::summary_request_params(&mut auto, Some("go"));
    assert_eq!(auto["tool_choice"], json!({"type": "auto"}));
}

/// (a) A later request whose first message carries the stored block replays it first, byte for
/// byte, with the harness text after it and the beta header.
#[tokio::test]
async fn a_later_request_replays_the_block_first_with_the_beta() {
    let sse = [
        r#"event: message_start
data: {"type":"message_start","message":{"id":"msg_2","usage":{"input_tokens":1,"output_tokens":1}}}"#,
        r#"event: message_delta
data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}"#,
        r#"event: message_stop
data: {"type":"message_stop"}"#,
    ]
    .join("\n\n")
        + "\n\n";
    let (base_url, captured) = serve(vec![Reply {
        status: 200,
        content_type: "text/event-stream",
        body: sse,
    }])
    .await;
    let model = model("claude-opus-5-5", &base_url);
    let context = Context {
        system_prompt: Some("system".into()),
        messages: vec![
            summary_message("claude-opus-5-5"),
            assistant("For Recipe, use title, ..."),
            user("Now do the same for Ingredient."),
        ],
        tools: None,
    };
    let options = super::AnthropicOptions::from_base(StreamOptions {
        api_key: Some("sk-ant-test".into()),
        ..Default::default()
    });
    let message = super::super::stream_anthropic(&model, &context, Some(&options))
        .result()
        .await;
    assert_eq!(message.stop_reason, StopReason::Stop, "{message:?}");
    let sent = captured.lock().unwrap()[0].clone();
    assert!(
        sent.header("anthropic-beta")
            .iter()
            .any(|value| value.split(',').any(|beta| beta.trim() == COMPACTION_BETA)),
        "{}",
        sent.head
    );
    let messages = sent.body["messages"].as_array().cloned().unwrap();
    assert_eq!(
        messages[0],
        json!({"role": "assistant", "content": [doc_block()]})
    );
    assert_eq!(
        messages[1]["content"][0]["text"],
        json!("## Files read\n- src/recipe.rs")
    );
    assert!(
        !sent.body.to_string().contains("the readable summary"),
        "the text summary is not sent beside the block"
    );
}

/// (d) Another model, or another provider, reads the readable summary: no block, no beta.
#[test]
fn another_model_reads_the_readable_summary() {
    let context = Context {
        system_prompt: None,
        messages: vec![summary_message("claude-opus-5-5"), user("next")],
        tools: None,
    };
    assert!(replayed(&model("claude-opus-5-5", "http://localhost"), &context).is_some());
    let sonnet = model("claude-sonnet-5", "http://localhost");
    assert_eq!(replayed(&sonnet, &context), None);
    let converted = super::super::convert::convert_messages(&context, &sonnet, false, None);
    assert_eq!(
        converted[0],
        json!({"role": "user", "content": "<summary>the readable summary</summary>"})
    );
    assert!(!json!(converted).to_string().contains("EuYBCkQY"));
}

/// (b) Every documented no-summary outcome and error ends in a failure (the session writes its
/// own summary); the ones the documentation says to retry are retried once, adjusted.
#[tokio::test]
async fn no_summary_outcomes_retry_once_where_documented_and_otherwise_fail() {
    let overloaded = json!({"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded", "details": {"error_code": "compaction_unavailable"}}});
    let nothing = json!({"type": "error", "error": {"type": "invalid_request_error", "message": "compaction_nothing_to_summarize"}});
    // (replies, requests made, succeeds)
    let cases: Vec<(&str, Vec<Reply>, usize, bool)> = vec![
        (
            "end_turn",
            vec![Reply::json(200, &no_summary("end_turn"))],
            1,
            false,
        ),
        (
            "refusal",
            vec![Reply::json(200, &no_summary("refusal"))],
            1,
            false,
        ),
        (
            "model_context_window_exceeded",
            vec![Reply::json(
                200,
                &no_summary("model_context_window_exceeded"),
            )],
            1,
            false,
        ),
        ("400", vec![Reply::json(400, &nothing)], 1, false),
        (
            "max_tokens then summary",
            vec![
                Reply::json(200, &no_summary("max_tokens")),
                Reply::json(200, &doc_reply()),
            ],
            2,
            true,
        ),
        (
            "tool_use twice",
            vec![
                Reply::json(200, &no_summary("tool_use")),
                Reply::json(200, &no_summary("tool_use")),
            ],
            2,
            false,
        ),
        (
            "529 compaction_unavailable then summary",
            vec![
                Reply::json(529, &overloaded),
                Reply::json(200, &doc_reply()),
            ],
            2,
            true,
        ),
    ];
    for (name, replies, requests, succeeds) in cases {
        let (base_url, captured) = serve(replies).await;
        let model = model("claude-opus-5-5", &base_url);
        let outcome = compact(&model, &doc_context(), request(Some("Summarize."))).await;
        assert_eq!(outcome.is_ok(), succeeds, "{name}: {outcome:?}");
        let sent = captured.lock().unwrap().clone();
        assert_eq!(sent.len(), requests, "{name}");
        if name.starts_with("max_tokens") {
            assert_eq!(sent[1].body["max_tokens"], json!(32_000), "{name}");
        }
        if name.starts_with("tool_use") {
            let retried = sent[1].body["compaction"]["instructions"].as_str().unwrap();
            assert!(retried.contains("Do not call any tools"), "{name}");
        }
        if let Err(failure) = outcome {
            if name != "400" {
                assert!(
                    failure.usage.is_some(),
                    "{name}: the attempts' usage is billed"
                );
            }
        }
    }
}
