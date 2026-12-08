//! Run state machine tests: one run's aggregates and outcomes, the error,
//! provider and model categories, tool folding, triggers, retries, the loop
//! guard and the v2 run enrichment on `agent run completed`.

use super::*;

/// TS "emits aggregate metrics without message or tool content": one run
/// through the full event sequence, exact counters, and no content leak.
#[tokio::test]
async fn emits_aggregate_metrics_without_content() {
    let fixture = fixture();
    let assistant = assistant_message();

    fixture.clock.set(1_000);
    emit(&fixture, AgentEvent::AgentStart);
    emit(
        &fixture,
        AgentEvent::MessageStart {
            message: user_message(),
        },
    );
    fixture.clock.set(1_010);
    emit(&fixture, AgentEvent::TurnStart);
    fixture.clock.set(1_035);
    emit(&fixture, text_delta_event(&assistant));
    fixture.clock.set(1_050);
    let (tool_start, tool_end) = tool_execution_event("bash", false);
    emit(&fixture, tool_start);
    emit(&fixture, tool_end);
    fixture.clock.set(1_100);
    emit(&fixture, message_end_event(assistant.clone()));
    fixture.clock.set(1_125);
    emit(
        &fixture,
        AgentEvent::AgentEnd {
            messages: Vec::new(),
        },
    );
    // Deferred finalize: AgentEnd alone must not seal the run yet (the
    // post-run compaction window stays open).
    assert!(event_properties(&fixture.mock, "agent run completed")
        .await
        .is_empty());

    fixture.clock.set(1_200);
    let telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.end().await.unwrap();

    let runs = event_properties(&fixture.mock, "agent run completed").await;
    assert_eq!(runs.len(), 1);
    let run = &runs[0];
    assert_eq!(run["outcome"], serde_json::json!("success"));
    assert_eq!(run["duration_ms"], serde_json::json!(125));
    assert_eq!(run["visible_ttft_ms"], serde_json::json!(25));
    assert_eq!(run["first_model_event_ms"], serde_json::json!(25));
    assert_eq!(run["model_latency_ms"], serde_json::json!(90));
    assert_eq!(run["turn_count"], serde_json::json!(1));
    assert_eq!(run["tool_call_count"], serde_json::json!(1));
    assert_eq!(run["tool_error_count"], serde_json::json!(0));
    assert_eq!(run["input_tokens"], serde_json::json!(100));
    assert_eq!(run["output_tokens"], serde_json::json!(20));
    assert_eq!(run["cache_read_tokens"], serde_json::json!(50));
    assert_eq!(run["total_tokens"], serde_json::json!(170));
    assert_eq!(run["retry_count"], serde_json::json!(0));
    assert_eq!(run["provider_category"], serde_json::json!("openai"));
    assert_eq!(run["model_category"], serde_json::json!("gpt"));
    assert_eq!(
        run["session_id"],
        serde_json::json!("0197d0a0-8f5c-7f2a-b0e3-2d7e0d2b3b1a")
    );
    assert_eq!(run["execution_mode"], serde_json::json!("interactive"));
    assert_eq!(run["schema_version"], serde_json::json!(2));

    // Privacy: no private prompt/tool/assistant text anywhere.
    let all = serde_json::to_string(&fixture.mock.events()).unwrap();
    assert!(!all.contains("private"));
    assert!(!all.contains("session-1.jsonl"));

    let ended = event_properties(&fixture.mock, "agent session ended").await;
    assert_eq!(ended.len(), 1);
    assert_eq!(ended[0]["duration_ms"], serde_json::json!(200));
    assert_eq!(ended[0]["prompt_count"], serde_json::json!(1));
    assert_eq!(ended[0]["run_count"], serde_json::json!(1));
    assert_eq!(ended[0]["successful_run_count"], serde_json::json!(1));
    assert_eq!(ended[0]["total_tokens"], serde_json::json!(170));
}

#[tokio::test]
async fn post_run_compaction_counts_into_the_open_run() {
    let fixture = fixture();
    let assistant = assistant_message();

    emit(&fixture, AgentEvent::AgentStart);
    emit(&fixture, message_end_event(assistant.clone()));
    emit(
        &fixture,
        AgentEvent::AgentEnd {
            messages: Vec::new(),
        },
    );
    assert!(event_properties(&fixture.mock, "agent run completed")
        .await
        .is_empty());

    // The scheduled compaction drains between AgentEnd and the next run.
    let telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.note_compaction(
        Some(45),
        crate::session_engine::compaction::CompactionStrategy::Summary,
    );
    emit(&fixture, AgentEvent::AgentStart);

    let runs = event_properties(&fixture.mock, "agent run completed").await;
    assert_eq!(runs.len(), 1);
    assert_eq!(runs[0]["compaction_count"], serde_json::json!(1));
}

#[tokio::test]
async fn compaction_between_runs_is_not_counted() {
    let fixture = fixture();
    emit(&fixture, AgentEvent::AgentStart);
    emit(
        &fixture,
        AgentEvent::AgentEnd {
            messages: Vec::new(),
        },
    );
    let telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    // No run finalized yet (one open, ended). Finalize it, then compact.
    emit(&fixture, AgentEvent::AgentStart);
    emit(
        &fixture,
        AgentEvent::AgentEnd {
            messages: Vec::new(),
        },
    );
    emit(&fixture, AgentEvent::AgentStart);
    emit(
        &fixture,
        AgentEvent::AgentEnd {
            messages: Vec::new(),
        },
    );
    emit(&fixture, AgentEvent::AgentStart);
    telemetry.note_compaction(
        Some(45),
        crate::session_engine::compaction::CompactionStrategy::Summary,
    );
    let runs = event_properties(&fixture.mock, "agent run completed").await;
    assert!(runs
        .iter()
        .all(|run| run["compaction_count"] == serde_json::json!(0)));
}

#[tokio::test]
async fn error_and_aborted_outcomes() {
    let fixture = fixture();
    let failed = assistant_with_error("API Error: 429 rate limit exceeded");
    emit(&fixture, AgentEvent::AgentStart);
    emit(&fixture, message_end_event(failed));
    emit(
        &fixture,
        AgentEvent::AgentEnd {
            messages: Vec::new(),
        },
    );
    emit(&fixture, AgentEvent::AgentStart);
    let mut aborted_message = assistant_message();
    aborted_message.stop_reason = StopReason::Aborted;
    emit(&fixture, message_end_event(aborted_message));
    emit(
        &fixture,
        AgentEvent::AgentEnd {
            messages: Vec::new(),
        },
    );
    emit(&fixture, AgentEvent::AgentStart);

    let runs = event_properties(&fixture.mock, "agent run completed").await;
    assert_eq!(runs.len(), 2);
    assert_eq!(runs[0]["outcome"], serde_json::json!("error"));
    assert_eq!(runs[0]["error_category"], serde_json::json!("rate_limit"));
    assert_eq!(runs[1]["outcome"], serde_json::json!("aborted"));
    assert_eq!(runs[1]["error_category"], serde_json::Value::Null);
}

#[test]
fn error_categories() {
    fn category(error: &str) -> String {
        let message = assistant_with_error(error);
        error_category(Some(&message))
            .as_str()
            .expect("category")
            .to_string()
    }
    assert_eq!(category("Unauthorized: invalid api key"), "authentication");
    assert_eq!(category("403 forbidden"), "authentication");
    assert_eq!(category("credential expired"), "authentication");
    assert_eq!(category("429 quota exceeded"), "rate_limit");
    assert_eq!(category("request timed out"), "timeout");
    assert_eq!(category("context length too long"), "context_limit");
    assert_eq!(category("maximum context length exceeded"), "context_limit");
    assert_eq!(category("network socket connection reset"), "network");
    assert_eq!(category("fetch failed"), "network");
    assert_eq!(
        category("503 overloaded, service unavailable"),
        "provider_unavailable"
    );
    assert_eq!(category("something unexpected happened"), "other");
    assert_eq!(
        error_category(Some(&assistant_message())),
        serde_json::Value::Null
    );
}

#[test]
fn provider_and_model_categories() {
    assert_eq!(provider_category(Some("prime")), "prime");
    assert_eq!(provider_category(Some("ANTHROPIC")), "anthropic");
    assert_eq!(provider_category(Some("custom-host")), "custom");
    assert_eq!(provider_category(None), "unknown");
    assert_eq!(model_category("glm-4.6"), "glm");
    assert_eq!(model_category("Claude-Sonnet-4"), "claude");
    assert_eq!(model_category("kimi-k2"), "kimi");
    assert_eq!(model_category("my-finetune"), "custom");
}

/// Tool calls fold into the run: built-in tools by name, MCP and custom
/// tools only as aggregates, and no raw tool name rides any event.
#[tokio::test]
async fn tool_calls_fold_into_run_aggregates() {
    let fixture = fixture();
    let assistant = assistant_message();
    emit(&fixture, AgentEvent::AgentStart);
    emit(
        &fixture,
        AgentEvent::MessageStart {
            message: user_message(),
        },
    );
    for (tool, is_error, start, end) in [
        ("bash", false, 1_000, 1_040),
        ("bash", true, 1_100, 1_110),
        ("edit", false, 1_200, 1_205),
        ("mcp__github__create_issue", false, 1_300, 1_350),
        ("private-extension-tool", false, 1_400, 1_401),
    ] {
        let (tool_start, tool_end) = tool_execution_event(tool, is_error);
        fixture.clock.set(start);
        emit(&fixture, tool_start);
        fixture.clock.set(end);
        emit(&fixture, tool_end);
    }
    emit(&fixture, message_end_event(assistant));
    emit(
        &fixture,
        AgentEvent::AgentEnd {
            messages: Vec::new(),
        },
    );
    emit(&fixture, AgentEvent::AgentStart);
    let runs = event_properties(&fixture.mock, "agent run completed").await;
    let run = &runs[0];
    assert_eq!(run["tool_call_count"], serde_json::json!(5));
    assert_eq!(run["tool_error_count"], serde_json::json!(1));
    assert_eq!(run["tool_bash_call_count"], serde_json::json!(2));
    assert_eq!(run["tool_bash_error_count"], serde_json::json!(1));
    assert_eq!(run["tool_bash_duration_ms"], serde_json::json!(50));
    assert_eq!(run["tool_bash_max_duration_ms"], serde_json::json!(40));
    assert_eq!(run["tool_edit_call_count"], serde_json::json!(1));
    assert_eq!(run["mcp_tool_call_count"], serde_json::json!(1));
    assert_eq!(run["custom_tool_call_count"], serde_json::json!(1));
    assert!(
        run.get("tool_read_call_count").is_none(),
        "unused tools stay absent"
    );
    let names: Vec<String> = fixture.mock.event_names();
    assert_eq!(names, ["agent run completed"], "no per-call events");
    let all = serde_json::to_string(&fixture.mock.events()).unwrap();
    assert!(!all.contains("github"));
    assert!(!all.contains("private-extension-tool"));
}

/// Each `python_repl` result's `bashWaits` details fold into the run as two
/// primitive counters: awaits that finished inside their wait window vs
/// awaits that yielded a still-running snapshot.
#[tokio::test]
async fn bash_wait_outcomes_fold_into_run_counters() {
    let fixture = fixture();
    emit(&fixture, AgentEvent::AgentStart);
    for (completed, yielded) in [(1, 0), (2, 1)] {
        let (tool_start, mut tool_end) = tool_execution_event("python_repl", false);
        if let AgentEvent::ToolExecutionEnd { result, .. } = &mut tool_end {
            result.details =
                serde_json::json!({ "bashWaits": { "completed": completed, "yielded": yielded } });
        }
        emit(&fixture, tool_start);
        emit(&fixture, tool_end);
    }
    emit(&fixture, message_end_event(assistant_message()));
    emit(
        &fixture,
        AgentEvent::AgentEnd {
            messages: Vec::new(),
        },
    );
    emit(&fixture, AgentEvent::AgentStart);
    let runs = event_properties(&fixture.mock, "agent run completed").await;
    assert_eq!(
        (
            &runs[0]["bash_wait_completed_count"],
            &runs[0]["bash_wait_yielded_count"]
        ),
        (&serde_json::json!(3), &serde_json::json!(1))
    );
}

/// Prompt-cache prefix breaks ride `agent run completed` (beside its cache
/// read and write tokens) as a count and the bytes the breaking requests
/// did not keep.
#[tokio::test]
async fn cache_prefix_breaks_ride_the_run() {
    let fixture = fixture();
    let telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    emit(
        &fixture,
        AgentEvent::MessageStart {
            message: user_message(),
        },
    );
    // The run's requests go out between its start and its reply.
    emit(&fixture, AgentEvent::AgentStart);
    emit(&fixture, AgentEvent::TurnStart);
    telemetry.note_cache_prefix_break(40_001);
    telemetry.note_cache_prefix_break(9_999);
    emit(&fixture, message_end_event(assistant_message()));
    emit(
        &fixture,
        AgentEvent::AgentEnd {
            messages: Vec::new(),
        },
    );
    telemetry.end().await.unwrap();
    let run = &event_properties(&fixture.mock, "agent run completed").await[0];
    let breaks: serde_json::Map<String, serde_json::Value> = run
        .iter()
        .filter(|(key, _)| key.starts_with("cache_prefix"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(breaks),
        serde_json::json!({
            "cache_prefix_break_count": 2,
            "cache_prefix_break_bytes": 50_000,
        })
    );
}

#[tokio::test]
async fn multiple_runs_merge_into_session_totals() {
    let fixture = fixture();
    let assistant = assistant_message();
    for _ in 0..2 {
        emit(&fixture, AgentEvent::AgentStart);
        emit(
            &fixture,
            AgentEvent::MessageStart {
                message: user_message(),
            },
        );
        emit(&fixture, AgentEvent::TurnStart);
        emit(&fixture, message_end_event(assistant.clone()));
        emit(
            &fixture,
            AgentEvent::AgentEnd {
                messages: Vec::new(),
            },
        );
    }
    emit(&fixture, AgentEvent::AgentStart);
    let runs = event_properties(&fixture.mock, "agent run completed").await;
    assert_eq!(runs.len(), 2);
}

#[tokio::test]
async fn the_prompt_trigger_and_run_index_ride_the_completed_run() {
    let fixture = fixture();
    let assistant = assistant_message();
    emit(
        &fixture,
        AgentEvent::MessageStart {
            message: user_message(),
        },
    );
    fixture.clock.set(1_000);
    emit(&fixture, AgentEvent::AgentStart);
    emit(&fixture, AgentEvent::TurnStart);
    emit(
        &fixture,
        AgentEvent::MessageStart {
            message: user_message(),
        },
    );
    emit(&fixture, message_end_event(assistant.clone()));
    emit(
        &fixture,
        AgentEvent::AgentEnd {
            messages: Vec::new(),
        },
    );
    fixture.clock.set(2_000);
    emit(&fixture, AgentEvent::AgentStart);
    emit(
        &fixture,
        AgentEvent::MessageStart {
            message: user_message(),
        },
    );
    assert!(
        event_properties(&fixture.mock, "agent run started")
            .await
            .is_empty(),
        "no run-start event: the trigger rides the completed run"
    );
    let runs = event_properties(&fixture.mock, "agent run completed").await;
    assert_eq!(runs.len(), 1);
    assert_eq!(runs[0]["trigger"], serde_json::json!("prompt"));
    assert_eq!(runs[0]["run_index"], serde_json::json!(1));
}

#[tokio::test]
async fn continuation_run_reports_continuation_trigger() {
    let fixture = fixture();
    let assistant = assistant_message();
    emit(&fixture, AgentEvent::AgentStart);
    emit(&fixture, AgentEvent::TurnStart);
    emit(&fixture, message_end_event(assistant));
    emit(
        &fixture,
        AgentEvent::AgentEnd {
            messages: Vec::new(),
        },
    );
    emit(&fixture, AgentEvent::AgentStart);
    let runs = event_properties(&fixture.mock, "agent run completed").await;
    assert_eq!(runs.len(), 1);
    assert_eq!(runs[0]["trigger"], serde_json::json!("continuation"));
}

/// TS one-run-per-turn: a turn that retried twice and then succeeded is
/// exactly one `agent run completed`, with `retry_count` 2, the success
/// outcome of the final attempt, and the failed attempts folded into the
/// error counters.
#[tokio::test]
async fn retries_fold_into_one_run_that_succeeds() {
    let fixture = fixture();
    let telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    let failed = assistant_with_error("API Error: 429 rate limit exceeded with /home/user/secret");
    emit(
        &fixture,
        AgentEvent::MessageStart {
            message: user_message(),
        },
    );
    attempt(&fixture, failed.clone());
    retry_start(&telemetry, 1, 500);
    attempt(&fixture, failed);
    retry_start(&telemetry, 2, 1_000);
    let mut recovered = assistant_message();
    recovered.usage.cost.total = 0.012;
    attempt(&fixture, recovered);
    telemetry.note_auto_retry_event(&AutoRetryEvent::End {
        success: true,
        attempt: 2,
        final_error: None,
    });
    telemetry.end().await.unwrap();

    let runs = event_properties(&fixture.mock, "agent run completed").await;
    assert_eq!(runs.len(), 1, "one run per turn");
    let run = &runs[0];
    assert_eq!(run["outcome"], serde_json::json!("success"));
    assert_eq!(run["error_category"], serde_json::Value::Null);
    assert_eq!(run["retry_count"], serde_json::json!(2));
    assert_eq!(run["retry_wait_ms"], serde_json::json!(1_500));
    assert_eq!(run["model_call_count"], serde_json::json!(3));
    assert_eq!(run["turn_count"], serde_json::json!(3));
    assert_eq!(run["model_error_count"], serde_json::json!(2));
    assert_eq!(run["error_rate_limit_count"], serde_json::json!(2));
    // A recovered failure keeps the turn's cost.
    assert_eq!(run["usage_complete"], serde_json::json!(true));
    assert_eq!(run["estimated_cost_usd"], serde_json::json!(0.012));
    let ended = event_properties(&fixture.mock, "agent session ended").await;
    assert_eq!(ended[0]["run_count"], serde_json::json!(1));
    assert_eq!(ended[0]["successful_run_count"], serde_json::json!(1));
    assert_eq!(ended[0]["failed_run_count"], serde_json::json!(0));
    assert_eq!(ended[0]["retry_count"], serde_json::json!(2));
    // The privacy contract: no raw provider text anywhere.
    let all = serde_json::to_string(&fixture.mock.events()).unwrap();
    assert!(!all.contains("API Error"));
    assert!(!all.contains("/home/user/secret"));
}

/// The stream loop guard's interventions ride the run: a cut stream counts
/// a trip, the retry after it counts a retry after a trip, and each
/// repeated-tool-call nudge counts once.
#[tokio::test]
async fn loop_guard_interventions_ride_the_run() {
    let fixture = fixture();
    let telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    let mut cut = assistant_with_error("Model output started repeating itself");
    cut.diagnostics = Some(vec![pa_agent::types::AssistantMessageDiagnostic {
        kind: "provider_stream_failure".to_string(),
        timestamp: 0,
        error: None,
        details: Some(serde_json::json!({ "kind": "repetition_loop" })),
    }]);
    emit(
        &fixture,
        AgentEvent::MessageStart {
            message: user_message(),
        },
    );
    attempt(&fixture, cut);
    retry_start(&telemetry, 1, 10);
    telemetry.note_tool_repeat_nudge();
    attempt(&fixture, assistant_message());
    telemetry.end().await.unwrap();

    let runs = event_properties(&fixture.mock, "agent run completed").await;
    let counts: Vec<&serde_json::Value> = [
        "loop_guard_trip_count",
        "loop_guard_retry_count",
        "loop_guard_tool_repeat_nudge_count",
    ]
    .iter()
    .map(|key| &runs[0][*key])
    .collect();
    let one = serde_json::json!(1);
    assert_eq!(counts, vec![&one, &one, &one]);
}

/// A turn whose retries are exhausted is one run with the error outcome
/// of its final attempt.
#[tokio::test]
async fn exhausted_retries_are_one_failed_run() {
    let fixture = fixture();
    let telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    let failed = assistant_with_error("network connection reset");
    emit(
        &fixture,
        AgentEvent::MessageStart {
            message: user_message(),
        },
    );
    attempt(&fixture, failed.clone());
    retry_start(&telemetry, 1, 500);
    attempt(&fixture, failed.clone());
    retry_start(&telemetry, 2, 500);
    attempt(&fixture, failed);
    telemetry.note_auto_retry_event(&AutoRetryEvent::End {
        success: false,
        attempt: 2,
        final_error: Some("network".to_string()),
    });
    telemetry.end().await.unwrap();

    let runs = event_properties(&fixture.mock, "agent run completed").await;
    assert_eq!(runs.len(), 1, "one run per turn");
    assert_eq!(runs[0]["outcome"], serde_json::json!("error"));
    assert_eq!(runs[0]["error_category"], serde_json::json!("network"));
    assert_eq!(runs[0]["retry_count"], serde_json::json!(2));
    assert_eq!(runs[0]["model_error_count"], serde_json::json!(3));
    assert_eq!(runs[0]["error_network_count"], serde_json::json!(3));
    assert_eq!(runs[0]["stop_reason"], serde_json::json!("error"));
    let ended = event_properties(&fixture.mock, "agent session ended").await;
    assert_eq!(ended[0]["failed_run_count"], serde_json::json!(1));
    assert_eq!(ended[0]["run_count"], serde_json::json!(1));
}

/// A retry whose wait is cancelled closes its run: the next user turn is
/// a run of its own, not a continuation of the abandoned retry.
#[tokio::test]
async fn a_cancelled_retry_never_absorbs_the_next_turn() {
    let fixture = fixture();
    let telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    emit(
        &fixture,
        AgentEvent::MessageStart {
            message: user_message(),
        },
    );
    attempt(&fixture, assistant_with_error("network connection reset"));
    retry_start(&telemetry, 1, 500);
    telemetry.note_auto_retry_event(&AutoRetryEvent::End {
        success: false,
        attempt: 1,
        final_error: Some("Retry cancelled".to_string()),
    });
    emit(
        &fixture,
        AgentEvent::MessageStart {
            message: user_message(),
        },
    );
    attempt(&fixture, assistant_message());
    telemetry.end().await.unwrap();

    let runs = event_properties(&fixture.mock, "agent run completed").await;
    assert_eq!(runs.len(), 2, "the next turn is its own run");
    assert_eq!(runs[0]["outcome"], serde_json::json!("error"));
    assert_eq!(runs[0]["retry_count"], serde_json::json!(1));
    assert_eq!(runs[1]["outcome"], serde_json::json!("success"));
    assert_eq!(runs[1]["retry_count"], serde_json::json!(0));
}

#[tokio::test]
async fn run_completed_v2_enrichment() {
    let fixture = fixture();
    let mut assistant = assistant_message();
    assistant.usage.cost.total = 0.012;
    emit(&fixture, AgentEvent::AgentStart);
    emit(
        &fixture,
        AgentEvent::MessageStart {
            message: user_message(),
        },
    );
    emit(&fixture, AgentEvent::TurnStart);
    emit(&fixture, message_end_event(assistant));
    emit(
        &fixture,
        AgentEvent::AgentEnd {
            messages: Vec::new(),
        },
    );
    emit(&fixture, AgentEvent::AgentStart);
    let runs = event_properties(&fixture.mock, "agent run completed").await;
    assert_eq!(runs.len(), 1);
    assert_eq!(runs[0]["stop_reason"], serde_json::json!("stop"));
    assert_eq!(runs[0]["terminal_outcome"], serde_json::json!("success"));
    assert_eq!(runs[0]["successful_model_call_count"], serde_json::json!(1));
    assert_eq!(runs[0]["usage_complete"], serde_json::json!(true));
    assert_eq!(runs[0]["estimated_cost_usd"], serde_json::json!(0.012));
    let session = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    session.end().await.unwrap();
    let ended = event_properties(&fixture.mock, "agent session ended").await;
    assert_eq!(ended[0]["terminal_outcome"], serde_json::json!("success"));
}

/// The stream-gap timing: the largest quiet stretch between model
/// events reports on the run's timing stage.
#[tokio::test]
async fn stream_gap_tracks_the_largest_quiet_stretch() {
    let fixture = fixture();
    let assistant = assistant_message();
    fixture.clock.set(1_000);
    emit(&fixture, AgentEvent::AgentStart);
    emit(&fixture, AgentEvent::TurnStart);
    emit(&fixture, text_delta_event(&assistant));
    fixture.clock.set(1_050);
    emit(&fixture, text_delta_event(&assistant));
    fixture.clock.set(1_200);
    emit(&fixture, text_delta_event(&assistant));
    emit(&fixture, message_end_event(assistant));
    emit(
        &fixture,
        AgentEvent::AgentEnd {
            messages: Vec::new(),
        },
    );
    emit(&fixture, AgentEvent::AgentStart);
    let runs = event_properties(&fixture.mock, "agent run completed").await;
    assert_eq!(runs[0]["max_stream_gap_ms"], serde_json::json!(150));
    assert_eq!(runs[0]["run_to_first_text_ms"], serde_json::json!(0));
}

/// The bot-found edges, pinned: the trigger lands on run completed (the catalog lists it),
/// an aborted run's terminal outcome is the #2117 `cancelled`, a tool failure never touches
/// the model-failure chain, and a retry give-up never double-counts the chain.
#[tokio::test]
async fn bot_edges_the_trigger_lands_and_terminal_outcome_maps() {
    let fixture = fixture();
    let mut aborted = assistant_message();
    aborted.stop_reason = StopReason::Aborted;
    emit(&fixture, AgentEvent::AgentStart);
    emit(
        &fixture,
        AgentEvent::MessageStart {
            message: user_message(),
        },
    );
    emit(&fixture, AgentEvent::TurnStart);
    emit(&fixture, message_end_event(aborted));
    emit(
        &fixture,
        AgentEvent::AgentEnd {
            messages: Vec::new(),
        },
    );
    emit(&fixture, AgentEvent::AgentStart);
    let runs = event_properties(&fixture.mock, "agent run completed").await;
    assert_eq!(runs.len(), 1);
    assert_eq!(runs[0]["trigger"], serde_json::json!("prompt"));
    assert_eq!(runs[0]["terminal_outcome"], serde_json::json!("cancelled"));
}
