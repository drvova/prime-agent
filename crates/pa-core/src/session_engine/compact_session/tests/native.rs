//! Compact-session tests, the provider-native family: a readable native compaction stands as
//! the summary and its payload rides the row and the replayed context; an opaque one rides
//! beside the session's own summary; a failure, or `compaction.native: false`, leaves the
//! session's own summary; a second native compaction leads with the first's payload.
use super::*;
use pa_ai::faux::{FauxNativeCompaction, FauxNativeReply};
use pa_ai::native_compaction::NativeSummary;

fn native_inputs() -> std::sync::Arc<NativeCompactionInputs> {
    std::sync::Arc::new(NativeCompactionInputs {
        system_prompt: Some("the session's system prompt".to_string()),
        tools: Vec::new(),
    })
}

fn options(model: pa_types::ai::Model, native: bool) -> CompactOptions<'static> {
    CompactOptions {
        model,
        api_key: None,
        custom_instructions: None,
        settings: super::super::compaction::CompactionSettings {
            keep_recent_tokens: 20,
            native,
            ..Default::default()
        },
        abort: None,
        harness_digest: None,
        auxiliary: None,
        summary_delta: None,
        semantic_edges: None,
        native: Some(native_inputs()),
    }
}

fn block(text: &str) -> serde_json::Value {
    serde_json::json!({"type": "compaction", "content": text, "signature": "sig"})
}

fn readable(replies: Vec<Result<FauxNativeReply, String>>) -> FauxNativeCompaction {
    FauxNativeCompaction {
        summary: NativeSummary::Readable,
        replies,
    }
}

fn reply(payload: serde_json::Value, summary: Option<&str>) -> FauxNativeReply {
    FauxNativeReply {
        payload,
        summary: summary.map(str::to_string),
        usage: pa_types::ai::Usage {
            input: 144,
            output: 276,
            total_tokens: 420,
            ..Default::default()
        },
    }
}

/// The first user message of the converted context: the compaction summary message.
fn summary_message(session: &SessionManager) -> pa_types::ai::UserMessage {
    let rebuilt = rebuilt_context_after_compaction(session);
    match super::super::messages::convert_to_llm(&rebuilt).remove(0) {
        AgentMessage::User(user) => user,
        other => panic!("expected the summary user message, got {other:?}"),
    }
}

/// A readable native compaction is the summary: no summary call, the payload on the row with
/// the harness text as its companion, and on the summary message the next request replays.
#[tokio::test]
async fn a_readable_native_compaction_stands_as_the_summary() {
    let registration = faux_registration();
    registration.set_native_compaction(Some(readable(vec![Ok(reply(
        block("the provider's summary"),
        Some("the provider's summary"),
    ))])));
    let tmp = tempfile::tempdir().unwrap();
    let mut session = session_with_turns(tmp.path(), 3);
    let CompactOutcome::Ran(run) =
        execute_compaction(&mut session, options(registration.get_model(), true))
            .await
            .unwrap()
    else {
        panic!("expected the compaction to run");
    };
    assert_eq!(registration.call_count(), 0, "no summary call");
    let native = run.entry.native.clone().expect("the payload rides the row");
    let details: CompactionDetails =
        serde_json::from_value(run.entry.details.clone().unwrap()).unwrap();
    assert_eq!(native.payload, block("the provider's summary"));
    assert_eq!(native.companion, summary_blocks(&details));
    assert_eq!(
        run.entry.summary,
        format!("the provider's summary{}", summary_blocks(&details))
    );
    assert_eq!(run.result.usage.map(|usage| usage.output), Some(276));
    let requests = registration.native_compaction_requests();
    assert_eq!(requests.len(), 1);
    assert_eq!(
        requests[0].context.system_prompt.as_deref(),
        Some("the session's system prompt")
    );
    assert!(requests[0]
        .instructions
        .as_deref()
        .is_some_and(|instructions| instructions.contains("## Goal")));
    // The replayed context carries the payload on the summary message, beside the text.
    let message = summary_message(&session);
    assert_eq!(message.native_compaction(), Some(native));
    assert!(message.content.text().contains("the provider's summary"));
    registration.unregister();
}

/// A native compaction that fails (a no-summary outcome or an error) leaves the session's own
/// summary, and nothing native on the row.
#[tokio::test]
async fn a_failed_native_compaction_falls_back_to_the_summary() {
    let registration = faux_registration();
    registration.set_native_compaction(Some(readable(vec![Err(
        "no compaction block (stop_reason end_turn)".to_string(),
    )])));
    let tmp = tempfile::tempdir().unwrap();
    let mut session = session_with_turns(tmp.path(), 3);
    let CompactOutcome::Ran(run) =
        execute_compaction(&mut session, options(registration.get_model(), true))
            .await
            .unwrap()
    else {
        panic!("expected the compaction to run");
    };
    assert_eq!(registration.native_compaction_requests().len(), 1);
    assert_eq!(
        registration.call_count(),
        1,
        "the session's own summary call"
    );
    assert!(run.entry.summary.contains("summarized goal"));
    assert_eq!(run.entry.native, None);
    assert_eq!(summary_message(&session).native_compaction(), None);
    registration.unregister();
}

/// `compaction.native: false` asks for no native compaction.
#[tokio::test]
async fn native_off_uses_the_summary() {
    let registration = faux_registration();
    registration.set_native_compaction(Some(readable(vec![Ok(reply(
        block("unused"),
        Some("unused"),
    ))])));
    let tmp = tempfile::tempdir().unwrap();
    let mut session = session_with_turns(tmp.path(), 3);
    let CompactOutcome::Ran(run) =
        execute_compaction(&mut session, options(registration.get_model(), false))
            .await
            .unwrap()
    else {
        panic!("expected the compaction to run");
    };
    assert!(registration.native_compaction_requests().is_empty());
    assert_eq!(registration.call_count(), 1);
    assert!(run.entry.summary.contains("summarized goal"));
    assert_eq!(run.entry.native, None);
    registration.unregister();
}

/// An opaque native compaction rides beside the session's own summary: the row's summary is
/// readable for every other model and reader, the payload is there for the model that wrote it.
#[tokio::test]
async fn an_opaque_native_compaction_keeps_a_readable_summary_beside_it() {
    let registration = faux_registration();
    let items = serde_json::json!([{"type": "compaction", "encrypted_content": "opaque"}]);
    registration.set_native_compaction(Some(FauxNativeCompaction {
        summary: NativeSummary::Opaque,
        replies: vec![Ok(reply(items.clone(), None))],
    }));
    let tmp = tempfile::tempdir().unwrap();
    let mut session = session_with_turns(tmp.path(), 3);
    let CompactOutcome::Ran(run) =
        execute_compaction(&mut session, options(registration.get_model(), true))
            .await
            .unwrap()
    else {
        panic!("expected the compaction to run");
    };
    assert_eq!(registration.native_compaction_requests().len(), 1);
    assert_eq!(registration.call_count(), 1, "the readable summary is ours");
    assert!(run.entry.summary.contains("summarized goal"));
    assert!(!run.entry.summary.contains("opaque"));
    assert_eq!(
        run.entry.native.as_ref().map(|native| &native.payload),
        Some(&items)
    );
    registration.unregister();
}

/// A second native compaction leads its request with the first's summary message, its payload
/// attached for the provider to replay.
#[tokio::test]
async fn a_second_native_compaction_leads_with_the_first() {
    let registration = faux_registration();
    registration.set_native_compaction(Some(readable(vec![
        Ok(reply(block("first"), Some("first"))),
        Ok(reply(block("second"), Some("second"))),
    ])));
    let tmp = tempfile::tempdir().unwrap();
    let mut session = session_with_turns(tmp.path(), 3);
    execute_compaction(&mut session, options(registration.get_model(), true))
        .await
        .unwrap();
    for i in 3..6 {
        session
            .append_message(AgentMessage::User(pa_types::ai::UserMessage {
                content: UserContent::Text(format!("turn {i} message with some more words")),
                timestamp: 0,
                rest: serde_json::Map::default(),
            }))
            .unwrap();
    }
    let CompactOutcome::Ran(run) =
        execute_compaction(&mut session, options(registration.get_model(), true))
            .await
            .unwrap()
    else {
        panic!("expected the second compaction to run");
    };
    assert_eq!(
        run.entry.native.as_ref().map(|native| &native.payload),
        Some(&block("second"))
    );
    let requests = registration.native_compaction_requests();
    assert_eq!(requests.len(), 2);
    let pa_types::ai::Message::User(first) = &requests[1].context.messages[0] else {
        panic!("the second request leads with the first compaction's summary message");
    };
    assert_eq!(
        first.native_compaction().map(|native| native.payload),
        Some(block("first"))
    );
    registration.unregister();
}
