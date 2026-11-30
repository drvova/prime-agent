use super::*;
use pa_agent::types::{TextContent, ToolCall, Usage};

fn reply(stop_reason: StopReason, content: Vec<AssistantContent>) -> AssistantMessage {
    AssistantMessage {
        content,
        api: String::new(),
        provider: "test".to_string(),
        model: "m".to_string(),
        response_model: None,
        response_id: None,
        diagnostics: None,
        usage: Usage::zero(),
        stop_reason,
        stop_reason_raw: None,
        error_message: None,
        timestamp: 0,
    }
}

fn text(text: &str) -> AssistantContent {
    AssistantContent::Text(TextContent {
        text: text.to_string(),
        text_signature: None,
    })
}

#[test]
fn only_a_clean_stop_that_owes_its_announced_step_or_wrote_its_call_as_text_stalls() {
    let stops = [
        // Announced steps that never ran.
        "I found the bug in `parse_header`.\n\nLet me fix it now.",
        "The build fails on a missing include.\nNext, I'll add it to `main.c`.",
        "**Now let me run the test suite:**",
        "Here is the plan:",
        "Now I\u{2019}ll patch the loader.",
        // Calls written as text.
        "<tool_call>\n{\"name\": \"eval\", \"arguments\": {\"code\": \"(bash \\\"make\\\")\"}}\n</tool_call>",
        "Running it:\n```json\n{\"name\":\"eval\",\"arguments\":{\"code\":\"(fs-read \\\"a\\\")\"}}\n```",
        "[TOOL_CALLS][{\"name\": \"eval\"}]",
        // Ends its turn as before.
        "The fix is in and all 42 tests pass.",
        "Let me know if you want the old behaviour back.",
        "I'll fix the parser if you want; it is a two-line change.",
        "Should I also update the docs?",
        "The build is running in the background. I'll check the result once its done notice arrives.",
        "Option 1 is simpler. If you pick it, I'll start with the config loader.",
        "Changes:\n- `a.rs`: the guard\n- `b.rs`: its test",
        "",
    ];
    let detected: Vec<Option<StalledReply>> = stops
        .iter()
        .map(|reply_text| StalledReply::of(&reply(StopReason::Stop, vec![text(reply_text)])))
        .collect();
    let announced = Some(StalledReply::AnnouncedAction);
    let textual = Some(StalledReply::TextToolCall);
    assert_eq!(
        detected,
        vec![
            announced, announced, announced, announced, announced, textual, textual, textual, None,
            None, None, None, None, None, None, None,
        ]
    );

    // A reply that makes a call runs it, and any other stop is its own failure or abort.
    let call = AssistantContent::ToolCall(ToolCall {
        id: "c1".to_string(),
        name: "eval".to_string(),
        arguments: serde_json::json!({"code": "(bash \"make\")"}),
        thought_signature: None,
    });
    let others = [
        reply(StopReason::Stop, vec![text("Let me run it."), call]),
        reply(StopReason::Length, vec![text("Let me run it.")]),
        reply(StopReason::Error, vec![text("Let me run it.")]),
        reply(StopReason::Aborted, vec![text("Let me run it.")]),
    ];
    assert_eq!(
        others.iter().map(StalledReply::of).collect::<Vec<_>>(),
        vec![None; 4]
    );
}
