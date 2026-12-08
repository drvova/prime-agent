//! The per-session counters: the facts that ride `agent session ended` and
//! the standalone events emitted at session end.

use super::*;

/// Skills, RLM child usage, MCP connector use, kernel boots, and feature
/// outcomes count into `agent session ended` instead of their own events.
#[tokio::test]
async fn session_counters_ride_session_ended() {
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    telemetry.note_skill_used();
    telemetry.note_skill_used();
    telemetry.note_child_usage_attributed(50_208, 2_929, 0, 0, 0.008_995_7);
    counters.note_mcp_connector_use();
    counters.note_kernel_bootstrap(true, true, 1_200);
    counters.note_kernel_bootstrap(false, false, 300);
    telemetry.note_feature_outcome("goal", "completed", Some("create"));
    telemetry.note_feature_outcome("not-a-feature", "completed", None);
    telemetry.end().await.unwrap();
    assert_eq!(fixture.mock.event_names(), ["agent session ended"]);
    let ended = &event_properties(&fixture.mock, "agent session ended").await[0];
    assert_eq!(ended["skill_use_count"], serde_json::json!(2));
    assert_eq!(ended["rlm_child_usage_count"], serde_json::json!(1));
    assert_eq!(ended["rlm_child_input_tokens"], serde_json::json!(50_208));
    assert_eq!(ended["rlm_child_output_tokens"], serde_json::json!(2_929));
    assert!((ended["rlm_child_cost"].as_f64().unwrap() - 0.008_995_7).abs() < 1e-9);
    assert_eq!(ended["mcp_connector_use_count"], serde_json::json!(1));
    assert_eq!(ended["kernel_bootstrap_count"], serde_json::json!(2));
    assert_eq!(ended["kernel_bootstrap_cold_count"], serde_json::json!(1));
    assert_eq!(ended["kernel_bootstrap_failed_count"], serde_json::json!(1));
    assert_eq!(ended["kernel_bootstrap_max_ms"], serde_json::json!(1_200));
    assert_eq!(ended["feature_goal_completed_count"], serde_json::json!(1));
    assert!(
        ended.get("web_search_count").is_none(),
        "a session that never searched carries no web search keys"
    );
}

/// Native web searches fold into `agent session ended`: counts, the
/// fallback and keyless shares, results, and the slowest latency; the
/// query and the provider never ride.
#[tokio::test]
async fn web_searches_fold_into_session_ended_without_the_query() {
    use crate::web_search::{ProviderFailure, ProviderId, SearchError, SearchReport};
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    let source = crate::web_search::SearchSource {
        title: "private title".to_string(),
        url: "https://private.example/".to_string(),
        snippet: None,
        published_date: None,
        author: None,
    };
    let failure = ProviderFailure {
        provider: ProviderId::Serper,
        reason: "401".to_string(),
        status: Some(401),
    };
    counters.note_web_search(&Ok(SearchReport {
        provider: ProviderId::Duckduckgo,
        response: crate::web_search::SearchResponse {
            sources: vec![source.clone(), source],
            ..Default::default()
        },
        failures: vec![failure.clone()],
        notes: Vec::new(),
        elapsed: std::time::Duration::from_millis(900),
    }));
    counters.note_web_search(&Err(SearchError {
        message: "private failure".to_string(),
        failures: vec![failure],
        elapsed: std::time::Duration::from_millis(2_500),
    }));
    telemetry.end().await.unwrap();
    let ended = &event_properties(&fixture.mock, "agent session ended").await[0];
    let web_search: serde_json::Map<String, serde_json::Value> = ended
        .iter()
        .filter(|(key, _)| key.starts_with("web_search"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(web_search),
        serde_json::json!({
            "web_search_count": 2,
            "web_search_failed_count": 1,
            "web_search_fallback_count": 1,
            "web_search_keyless_count": 1,
            "web_search_result_count": 2,
            "web_search_max_ms": 2_500,
        })
    );
    let all = serde_json::to_string(&fixture.mock.events()).unwrap();
    assert!(!all.contains("private"));
}

/// Thinned request views fold into `agent session ended` as counts and
/// sizes only; the session's sum over every thinning request.
#[tokio::test]
async fn context_thinning_folds_into_session_ended() {
    use crate::session_engine::context_thinning::ThinningStats;
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    counters.note_context_thinning(&ThinningStats {
        thinned_results: 3,
        chars_saved: 40_001,
    });
    counters.note_context_thinning(&ThinningStats {
        thinned_results: 5,
        chars_saved: 60_000,
    });
    telemetry.end().await.unwrap();
    let ended = &event_properties(&fixture.mock, "agent session ended").await[0];
    let thinning: serde_json::Map<String, serde_json::Value> = ended
        .iter()
        .filter(|(key, _)| key.starts_with("context_thinned"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(thinning),
        serde_json::json!({
            "context_thinned_request_count": 2,
            "context_thinned_result_count": 8,
            "context_thinned_chars_saved": 100_001,
            "context_thinned_tokens_saved": 25_001,
        })
    );
}

/// The nested context files a session appended ride `agent session ended` as one count.
#[tokio::test]
async fn nested_context_files_fold_into_session_ended() {
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    counters.note_nested_context_file();
    counters.note_nested_context_file();
    telemetry.end().await.unwrap();
    let ended = &event_properties(&fixture.mock, "agent session ended").await[0];
    assert_eq!(
        ended.get("nested_context_file_count"),
        Some(&serde_json::json!(2))
    );
}

/// The todo adoption counts of a session whose one run's cells left `lists`, under a watched
/// root session's todo reminder.
async fn todo_adoption(lists: &[pa_types::todo::TodoList]) -> Vec<serde_json::Value> {
    struct Watched;
    impl crate::interaction::InteractionSurface for Watched {
        fn user_available(&self) -> bool {
            true
        }
        fn publish(&self, _event: crate::interaction::InteractionEvent) {}
        fn persisted_todos(&self) -> Option<pa_types::todo::TodoList> {
            None
        }
    }
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    let dir = tempfile::tempdir().unwrap();
    let settings =
        crate::settings::SettingsManager::in_memory(&crate::settings::Settings::default());
    let reminder = crate::session_engine::todo_reminder::TodoReminder::for_session(
        0,
        &crate::interaction::InteractionHub::with_surface(Arc::new(Watched)),
        None,
        Arc::clone(&counters),
        crate::session_engine::todo_reminder::TodoSettings {
            turn_end_max: 3,
            eager: crate::settings::TodoEagerSetting::Default,
        },
        crate::session_engine::cost_limits::CostMeterSeed::of(
            &crate::session::manager::SessionManager::in_memory(dir.path()),
            &settings,
            dir.path(),
        )
        .gate(crate::interaction::InteractionHub::headless(), counters),
    );
    for list in lists {
        reminder.cell_finished(list);
    }
    telemetry.end().await.unwrap();
    event_properties(&fixture.mock, "agent todos and questions")
        .await
        .into_iter()
        .map(|properties| {
            properties
                .into_iter()
                .filter(|(key, _)| key.starts_with("todo_") || key.starts_with("multi_"))
                .collect()
        })
        .collect()
}

/// The reminder's counts ride `agent todos and questions`: a run told at its fourth cell that
/// then sets a list counts one reminder, one list set after it, and one multi-cell turn.
#[tokio::test]
async fn the_todo_reminder_counts_ride_the_todo_adoption_event() {
    let set = pa_types::todo::TodoList {
        items: vec![pa_types::todo::TodoItem {
            id: "1".to_string(),
            text: "step".to_string(),
            status: pa_types::todo::TodoStatus::Pending,
            note: None,
            phase: None,
        }],
    };
    let mut lists = vec![pa_types::todo::TodoList::default(); 4];
    lists.push(set);
    assert_eq!(
        todo_adoption(&lists).await,
        vec![serde_json::json!({
            "todo_list_set_count": 0,
            "todo_item_done_count": 0,
            "todo_reminder_count": 1,
            "todo_set_after_reminder_count": 1,
            "multi_cell_turn_count": 1,
            "todo_item_dropped_count": 0,
            "todo_turn_end_reminder_count": 0,
            "todo_turn_end_continue_count": 0,
            "todo_turn_end_reminder_headless_count": 0,
            "todo_turn_end_continue_headless_count": 0,
        })]
    );
}

/// A session that ran a turn of 4 or more cells sends the todo adoption event though nothing
/// else counted in it (no `todo` or `ask` call reached the hub, no reminder was told: the run
/// finished its list in its first cell), so the adoption counts have a denominator; one whose
/// turns stayed shorter sends none.
#[tokio::test]
async fn a_multi_cell_turn_alone_sends_the_todo_adoption_event() {
    let finished = pa_types::todo::TodoList {
        items: vec![pa_types::todo::TodoItem {
            id: "1".to_string(),
            text: "step".to_string(),
            status: pa_types::todo::TodoStatus::Done,
            note: None,
            phase: None,
        }],
    };
    assert_eq!(
        (
            todo_adoption(&vec![finished.clone(); 3]).await,
            todo_adoption(&vec![finished; 4]).await,
        ),
        (
            Vec::new(),
            vec![serde_json::json!({
                "todo_list_set_count": 0,
                "todo_item_done_count": 0,
                "todo_reminder_count": 0,
                "todo_set_after_reminder_count": 0,
                "multi_cell_turn_count": 1,
                "todo_item_dropped_count": 0,
                "todo_turn_end_reminder_count": 0,
                "todo_turn_end_continue_count": 0,
                "todo_turn_end_reminder_headless_count": 0,
                "todo_turn_end_continue_headless_count": 0,
            })]
        )
    );
}

/// Goal verification and budget facts ride their own `agent goal verification` event at session
/// end (never new keys on `agent session ended`, which sits at the 128-key cap).
#[tokio::test]
async fn goal_verification_facts_ride_their_own_event() {
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    for fact in [
        GoalTelemetryFact::CheckRun,
        GoalTelemetryFact::CheckFailed,
        GoalTelemetryFact::CheckSkipped,
        GoalTelemetryFact::CheckRun,
        GoalTelemetryFact::JudgeCall,
        GoalTelemetryFact::JudgeNotMet,
        GoalTelemetryFact::CostBudgetStop,
    ] {
        counters.note_goal(fact);
    }
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent goal verification"]
    );
    let goal = &event_properties(&fixture.mock, "agent goal verification").await[0];
    let counts: serde_json::Map<String, serde_json::Value> = goal
        .iter()
        .filter(|(key, _)| key.starts_with("goal_"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(counts),
        serde_json::json!({
            "goal_check_run_count": 2,
            "goal_check_failed_count": 1,
            "goal_check_skipped_count": 1,
            "goal_judge_call_count": 1,
            "goal_judge_not_met_count": 1,
            "goal_token_budget_stop_count": 0,
            "goal_cost_budget_stop_count": 1,
        })
    );
    let ended = &event_properties(&fixture.mock, "agent session ended").await[0];
    assert!(ended.keys().all(|key| !key.starts_with("goal_")));
}

/// The provider layer's Responses transport counts ride their own `agent responses transport`
/// event at session end (counts only), and the session ended event carries none of them.
#[tokio::test]
async fn responses_transport_counts_ride_their_own_event() {
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    counters.note_responses_transport(pa_ai::responses_transport::ResponsesTransportCounts {
        websocket_requests: 3,
        delta_requests: 2,
        full_context_requests: 1,
        stale_continuation_retries: 1,
        auto_websocket: 2,
        auto_sse_one_shot: 1,
        probes: 1,
        ..Default::default()
    });
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent responses transport"]
    );
    let transport = &event_properties(&fixture.mock, "agent responses transport").await[0];
    let counts: serde_json::Map<String, serde_json::Value> = transport
        .iter()
        .filter(|(key, _)| key.starts_with("responses_"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(counts),
        serde_json::json!({
            "responses_websocket_request_count": 3,
            "responses_delta_request_count": 2,
            "responses_full_context_request_count": 1,
            "responses_sse_fallback_count": 0,
            "responses_stale_continuation_retry_count": 1,
            "responses_auto_websocket_count": 2,
            "responses_auto_sse_one_shot_count": 1,
            "responses_auto_sse_no_websocket_wire_count": 0,
            "responses_auto_sse_unsupported_count": 0,
            "responses_auto_sse_demoted_count": 0,
            "responses_probe_count": 1,
            "responses_probe_failed_count": 0,
            "responses_websocket_without_wire_count": 0,
        })
    );
    let ended = &event_properties(&fixture.mock, "agent session ended").await[0];
    assert!(ended.keys().all(|key| !key.starts_with("responses_")));
}

/// The worker's endpoint discovery counts ride their own `agent endpoint discovery` event at
/// session end (counts only).
#[tokio::test]
async fn endpoint_discovery_counts_ride_their_own_event() {
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    counters.note_endpoint_discovery(pa_ai::responses_transport::DiscoveryCounts {
        probes: 3,
        found_responses: 1,
        found_websocket: 1,
        upgrades: 1,
        demotions: 0,
    });
    telemetry.end().await.unwrap();
    let discovery = &event_properties(&fixture.mock, "agent endpoint discovery").await[0];
    let counts: serde_json::Map<String, serde_json::Value> = discovery
        .iter()
        .filter(|(key, _)| key.starts_with("endpoint_"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(counts),
        serde_json::json!({
            "endpoint_probe_count": 3,
            "endpoint_found_responses_count": 1,
            "endpoint_found_websocket_count": 1,
            "endpoint_upgrade_count": 1,
            "endpoint_demotion_count": 0,
        })
    );
}

/// Kernel `web.read` outcomes ride their own `agent web reads` event at session end (counts by
/// kind, never a URL), and a session that read nothing sends none.
#[tokio::test]
async fn web_reads_ride_their_own_event() {
    use crate::web_read::{ReadKind, ReadOutcome};
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    for (outcome, ms) in [
        (
            ReadOutcome::Read {
                kind: ReadKind::Site,
                truncated: false,
            },
            120,
        ),
        (
            ReadOutcome::Read {
                kind: ReadKind::Pdf,
                truncated: true,
            },
            900,
        ),
        (
            ReadOutcome::Read {
                kind: ReadKind::Page,
                truncated: false,
            },
            40,
        ),
        (ReadOutcome::Failed, 300),
    ] {
        counters.note_web_read(outcome, std::time::Duration::from_millis(ms));
    }
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent web reads"]
    );
    let reads = &event_properties(&fixture.mock, "agent web reads").await[0];
    let counts: serde_json::Map<String, serde_json::Value> = reads
        .iter()
        .filter(|(key, _)| key.starts_with("web_read_"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(counts),
        serde_json::json!({
            "web_read_count": 4,
            "web_read_failed_count": 1,
            "web_read_site_count": 1,
            "web_read_pdf_count": 1,
            "web_read_page_count": 1,
            "web_read_transformed_count": 0,
            "web_read_truncated_count": 1,
            "web_read_max_ms": 900,
        })
    );
}

/// Kernel `fs.*` searches ride their own `agent fs search` event at session end (counts by
/// operation, never a pattern or path), and a session that never searched sends none.
#[tokio::test]
async fn fs_searches_ride_their_own_event() {
    use crate::fs_search::{FsOperation, ListingUse, SearchFact};
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    for (operation, results, truncated, ms, listing) in [
        (
            FsOperation::Grep,
            Some(12),
            false,
            30,
            Some(ListingUse::Miss),
        ),
        (
            FsOperation::Grep,
            Some(100),
            true,
            250,
            Some(ListingUse::Hit),
        ),
        (
            FsOperation::Glob,
            Some(7),
            false,
            5,
            Some(ListingUse::Walked),
        ),
        (FsOperation::Find, None, false, 1, None),
    ] {
        counters.note_fs_search(SearchFact {
            operation,
            results,
            truncated,
            elapsed: std::time::Duration::from_millis(ms),
            listing,
        });
    }
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent fs search"]
    );
    let search = &event_properties(&fixture.mock, "agent fs search").await[0];
    let counts: serde_json::Map<String, serde_json::Value> = search
        .iter()
        .filter(|(key, _)| key.starts_with("fs_"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(counts),
        serde_json::json!({
            "fs_grep_count": 2,
            "fs_glob_count": 1,
            "fs_find_count": 1,
            "fs_search_failed_count": 1,
            "fs_search_truncated_count": 1,
            "fs_search_result_count": 119,
            "fs_search_max_ms": 250,
            "fs_listing_cache_hit_count": 1,
            "fs_listing_cache_miss_count": 1,
        })
    );
}

/// Kernel `fs.read`/`fs.edit` calls ride their own `agent fs edit` event at session end (counts
/// by outcome, never a path or content), and a session that never used them sends none.
#[tokio::test]
async fn fs_edits_ride_their_own_event() {
    use crate::fs_edit::{EditFact, FsEditOperation};
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    for fact in [
        EditFact::Read { lines: 40 },
        EditFact::Read { lines: 2 },
        EditFact::Failed {
            operation: FsEditOperation::Read,
        },
        EditFact::Applied { edits: 3 },
        EditFact::Rejected { stale: 2 },
        EditFact::Failed {
            operation: FsEditOperation::Edit,
        },
        EditFact::Written { created: true },
        EditFact::Written { created: false },
        EditFact::Failed {
            operation: FsEditOperation::Write,
        },
    ] {
        counters.note_fs_edit(fact);
    }
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent fs edit"]
    );
    let edits = &event_properties(&fixture.mock, "agent fs edit").await[0];
    let counts: serde_json::Map<String, serde_json::Value> = edits
        .iter()
        .filter(|(key, _)| key.starts_with("fs_"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(counts),
        serde_json::json!({
            "fs_read_count": 2,
            "fs_read_line_count": 42,
            "fs_read_failed_count": 1,
            "fs_edit_count": 1,
            "fs_edit_op_count": 3,
            "fs_edit_rejected_count": 1,
            "fs_edit_stale_anchor_count": 2,
            "fs_edit_failed_count": 1,
            "fs_write_count": 2,
            "fs_write_created_count": 1,
            "fs_write_failed_count": 1,
            "fs_outline_count": 0,
            "fs_outline_definition_count": 0,
        })
    );
}

/// Kernel `schedule.*` calls ride their own `agent repl schedule` event at session end (counts by
/// kind, never a prompt or schedule), and a session that never scheduled sends none.
#[tokio::test]
async fn repl_schedules_ride_their_own_event() {
    use crate::session_engine::runtime::ScheduleFact;
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    for fact in [
        ScheduleFact::AddedOnce,
        ScheduleFact::AddedRecurring,
        ScheduleFact::AddedRecurring,
        ScheduleFact::Listed,
        ScheduleFact::Cancelled,
        ScheduleFact::Rejected,
    ] {
        counters.note_repl_schedule(fact);
    }
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent repl schedule"]
    );
    let schedule = &event_properties(&fixture.mock, "agent repl schedule").await[0];
    let counts: serde_json::Map<String, serde_json::Value> = schedule
        .iter()
        .filter(|(key, _)| key.starts_with("schedule_"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(counts),
        serde_json::json!({
            "schedule_once_added_count": 1,
            "schedule_recurring_added_count": 2,
            "schedule_list_count": 1,
            "schedule_cancelled_count": 1,
            "schedule_rejected_count": 1,
        })
    );
}

/// Kernel `checkpoint.*` calls ride their own `agent repl checkpoint` event at session end
/// (counts by outcome, never a label or path), and a session that never checkpointed sends none.
#[tokio::test]
async fn repl_checkpoints_ride_their_own_event() {
    use crate::session_engine::checkpoint_host::CheckpointFact;
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    for fact in [
        CheckpointFact::Created,
        CheckpointFact::Created,
        CheckpointFact::Listed,
        CheckpointFact::Restored,
        CheckpointFact::RestoreDeclined,
        CheckpointFact::RestoreDisabled,
        CheckpointFact::Failed,
    ] {
        counters.note_repl_checkpoint(fact);
    }
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent repl checkpoint"]
    );
    let checkpoint = &event_properties(&fixture.mock, "agent repl checkpoint").await[0];
    let counts: serde_json::Map<String, serde_json::Value> = checkpoint
        .iter()
        .filter(|(key, _)| key.starts_with("checkpoint_"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(counts),
        serde_json::json!({
            "checkpoint_created_count": 2,
            "checkpoint_list_count": 1,
            "checkpoint_restored_count": 1,
            "checkpoint_restore_declined_count": 1,
            "checkpoint_restore_disabled_count": 1,
            "checkpoint_failed_count": 1,
        })
    );
}

/// Kernel `usage.get()` reads ride their own `agent usage reads` event at session end (a count,
/// never a cost or a token number), and a session that never read its usage sends none.
#[tokio::test]
async fn usage_reads_ride_their_own_event() {
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    counters.note_usage_read();
    counters.note_usage_read();
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent usage reads"]
    );
    let reads = &event_properties(&fixture.mock, "agent usage reads").await[0];
    let counts: serde_json::Map<String, serde_json::Value> = reads
        .iter()
        .filter(|(key, _)| key.starts_with("usage_"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(counts),
        serde_json::json!({"usage_read_count": 2})
    );
}

/// Spills and kernel `ctx.*` reads ride their own `agent context paging` event at session end
/// (counts and a size bucket, never a handle or text).
#[tokio::test]
async fn context_paging_rides_its_own_event() {
    use crate::kernel::spill::host::CtxRead;
    use crate::kernel::spill::SpillFact;

    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    counters.note_spill(SpillFact::Queued { bytes: 2_000_000 });
    counters.note_spill(SpillFact::Queued { bytes: 48_211 });
    counters.note_spill(SpillFact::NotStored);
    counters.note_spill(SpillFact::Evicted);
    counters.note_ctx_read(CtxRead::Page);
    counters.note_ctx_read(CtxRead::Page);
    counters.note_ctx_read(CtxRead::Grep);
    counters.note_ctx_read(CtxRead::Info);
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent context paging"]
    );
    let paging = &event_properties(&fixture.mock, "agent context paging").await[0];
    let counts: serde_json::Map<String, serde_json::Value> = paging
        .iter()
        .filter(|(key, _)| key.starts_with("spill_") || key.starts_with("ctx_"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(counts),
        serde_json::json!({
            "spill_count": 2,
            "spill_bytes_bucket": "lt_16mb",
            "spill_not_stored_count": 1,
            "spill_evicted_count": 1,
            "ctx_page_count": 2,
            "ctx_grep_count": 1,
            "ctx_tail_count": 0,
            "ctx_info_count": 1,
        })
    );
}

/// Kernel `worktree` operations ride their own `agent worktrees` event at session end (counts by
/// outcome, never a name or a path).
#[tokio::test]
async fn worktree_operations_ride_their_own_event() {
    use crate::worktree_host::WorktreeFact;
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    for fact in [
        WorktreeFact::Created,
        WorktreeFact::Created,
        WorktreeFact::Conflicted,
        WorktreeFact::Merged,
        WorktreeFact::Removed,
    ] {
        counters.note_worktree(fact);
    }
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent worktrees"]
    );
    let worktrees = &event_properties(&fixture.mock, "agent worktrees").await[0];
    let counts: serde_json::Map<String, serde_json::Value> = worktrees
        .iter()
        .filter(|(key, _)| key.starts_with("worktree_"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(counts),
        serde_json::json!({
            "worktree_created_count": 2,
            "worktree_diff_count": 0,
            "worktree_merged_count": 1,
            "worktree_branched_count": 0,
            "worktree_conflict_count": 1,
            "worktree_removed_count": 1,
            "worktree_failed_count": 0,
        })
    );
}

/// Rate-limited `agent_message.send` deliveries ride their own `agent messages` event at session
/// end (a count, never a target or a body), and a session never throttled sends none.
#[tokio::test]
async fn agent_message_throttles_ride_their_own_event() {
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    counters.note_agent_message_refusals(AgentMessageRefusals {
        throttled: 1,
        wake_refused: 0,
    });
    counters.note_agent_message_refusals(AgentMessageRefusals {
        throttled: 3,
        wake_refused: 2,
    });
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent messages"]
    );
    let messages = &event_properties(&fixture.mock, "agent messages").await[0];
    let counts: serde_json::Map<String, serde_json::Value> = messages
        .iter()
        .filter(|(key, _)| key.starts_with("agent_message_"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(counts),
        serde_json::json!({
            "agent_message_throttled_count": 4,
            "agent_message_wake_refused_count": 2,
        })
    );
}

/// `agent_message.wait` outcomes ride their own `agent message waits` event at session end
/// (counts by outcome, never a sender).
#[tokio::test]
async fn agent_message_waits_ride_their_own_event() {
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    for outcome in ["message", "timeout", "timeout", "cycle"] {
        counters.note_agent_message_wait(outcome);
    }
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent message waits"]
    );
    let waits = &event_properties(&fixture.mock, "agent message waits").await[0];
    let counts: serde_json::Map<String, serde_json::Value> = waits
        .iter()
        .filter(|(key, _)| key.starts_with("agent_message_wait_"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(counts),
        serde_json::json!({
            "agent_message_wait_message_count": 1,
            "agent_message_wait_timeout_count": 2,
            "agent_message_wait_cycle_count": 1,
            "agent_message_wait_no_sender_count": 0,
        })
    );
}

/// Kernel `rlm.abort` calls ride their own `agent rlm child abort` event at session end (counts
/// by outcome, never a child id), and a session that never aborted sends none.
#[tokio::test]
async fn rlm_child_aborts_ride_their_own_event() {
    use crate::session_engine::rlm_host::RlmAbortOutcome;
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    for outcome in [
        Some(RlmAbortOutcome::Aborted),
        Some(RlmAbortOutcome::Aborted),
        Some(RlmAbortOutcome::Idle),
        None,
    ] {
        counters.note_rlm_abort(outcome);
    }
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent rlm child abort"]
    );
    let abort = &event_properties(&fixture.mock, "agent rlm child abort").await[0];
    let counts: serde_json::Map<String, serde_json::Value> = abort
        .iter()
        .filter(|(key, _)| key.starts_with("rlm_abort_"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(counts),
        serde_json::json!({
            "rlm_abort_aborted_count": 2,
            "rlm_abort_idle_count": 1,
            "rlm_abort_failed_count": 1,
        })
    );
}

/// Cells that continued in the background, and the source of each armed cell window, ride their
/// own `agent repl background cells` event at session end (counts only: never code, output, a
/// cell id, or a duration).
#[tokio::test]
async fn background_cells_ride_their_own_event() {
    use crate::kernel::cell_window::CellWindowSource;
    use crate::kernel::shared::BackgroundCellFact;
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    for fact in [
        BackgroundCellFact::Backgrounded,
        BackgroundCellFact::Backgrounded,
        BackgroundCellFact::Backgrounded,
        BackgroundCellFact::EndedOk {
            ran_for: Some(std::time::Duration::from_secs(90)),
        },
        BackgroundCellFact::Interrupted,
    ] {
        counters.note_background_cell(fact);
    }
    for source in [
        CellWindowSource::Learned,
        CellWindowSource::Learned,
        CellWindowSource::ModelTimeout,
        CellWindowSource::ColdDefault,
    ] {
        counters.note_cell_window(source);
    }
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent repl background cells"]
    );
    let cells = &event_properties(&fixture.mock, "agent repl background cells").await[0];
    let counts: serde_json::Map<String, serde_json::Value> = cells
        .iter()
        .filter(|(key, _)| key.starts_with("cell_"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(counts),
        serde_json::json!({
            "cell_backgrounded_count": 3,
            "cell_background_ok_count": 1,
            "cell_background_error_count": 0,
            "cell_background_interrupted_count": 1,
            "cell_window_learned_count": 2,
            "cell_window_timeout_count": 1,
            "cell_window_setting_count": 0,
            "cell_window_default_count": 1,
        })
    );
}

/// Kernel user pings (`agent-send to: 'user`) and `model.set_effort(...)` calls ride their own `agent repl
/// notify` event at session end (counts only, never a message or a level).
#[tokio::test]
async fn repl_notifications_and_effort_switches_ride_their_own_event() {
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    counters.note_notification(true);
    counters.note_notification(false);
    counters.note_effort_switch(true);
    counters.note_effort_switch(false);
    counters.note_effort_switch(false);
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent repl notify"]
    );
    let notify = &event_properties(&fixture.mock, "agent repl notify").await[0];
    let counts: serde_json::Map<String, serde_json::Value> = notify
        .iter()
        .filter(|(key, _)| key.starts_with("notify_") || key.starts_with("effort_"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(counts),
        serde_json::json!({
            "notify_count": 2,
            "notify_undelivered_count": 1,
            "effort_set_count": 1,
            "effort_refused_count": 2,
        })
    );
}

/// Kernel `rlm.decide(...)` outcomes ride their own `agent repl decide` event at session end
/// (counts only, never a question or a choice).
#[tokio::test]
async fn repl_decisions_ride_their_own_event() {
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    for fact in [
        DecideFact::Decided,
        DecideFact::Decided,
        DecideFact::Limited,
        DecideFact::Failed,
        DecideFact::Decided,
    ] {
        counters.note_decision(fact);
    }
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent repl decide"]
    );
    let decide = &event_properties(&fixture.mock, "agent repl decide").await[0];
    let counts: serde_json::Map<String, serde_json::Value> = decide
        .iter()
        .filter(|(key, _)| key.starts_with("decide_"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(counts),
        serde_json::json!({
            "decide_count": 3,
            "decide_limited_count": 1,
            "decide_failed_count": 1,
        })
    );
}

/// Re-reads of seen files ride their own `agent fs rereads` event at session end (counts only,
/// never a path or content).
#[tokio::test]
async fn rereads_ride_their_own_event() {
    use crate::fs_edit::RereadFact;
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    for fact in [
        RereadFact::Unchanged,
        RereadFact::Unchanged,
        RereadFact::Diff,
        RereadFact::Full,
    ] {
        counters.note_reread(fact);
    }
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent fs rereads"]
    );
    let rereads = &event_properties(&fixture.mock, "agent fs rereads").await[0];
    let counts: serde_json::Map<String, serde_json::Value> = rereads
        .iter()
        .filter(|(key, _)| key.starts_with("fs_reread_"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(counts),
        serde_json::json!({
            "fs_reread_unchanged_count": 2,
            "fs_reread_diff_count": 1,
            "fs_reread_full_count": 1,
        })
    );
}

/// Kernel `rlm.reload()` and `settings.get()` calls ride their own `agent repl reload` event at
/// session end (counts only, never a skill name or a setting value).
#[tokio::test]
async fn repl_reloads_and_settings_reads_ride_their_own_event() {
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    counters.note_repl_reload(2);
    counters.note_repl_reload(0);
    counters.note_repl_settings_read();
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent repl reload"]
    );
    let reload = &event_properties(&fixture.mock, "agent repl reload").await[0];
    let counts: serde_json::Map<String, serde_json::Value> = reload
        .iter()
        .filter(|(key, _)| key.starts_with("repl_"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(counts),
        serde_json::json!({
            "repl_reload_count": 2,
            "repl_reload_skills_added_count": 2,
            "repl_settings_get_count": 1,
        })
    );
}

/// Kernel `mcp.login` outcomes and past-session recall ride their own `agent kernel login and
/// recall` event at session end (counts only), and a session that used neither sends none.
#[tokio::test]
async fn kernel_login_and_recall_ride_their_own_event() {
    use crate::session_engine::session_search::SessionRecallFact;
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    counters.note_kernel_mcp_login(Some(true));
    counters.note_kernel_mcp_login(Some(false));
    counters.note_kernel_mcp_login(None);
    for fact in [
        SessionRecallFact::Searched { hits: 3 },
        SessionRecallFact::Searched { hits: 0 },
        SessionRecallFact::Read,
        SessionRecallFact::Failed,
    ] {
        counters.note_session_recall(fact);
    }
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent kernel login and recall"]
    );
    let recall = &event_properties(&fixture.mock, "agent kernel login and recall").await[0];
    let counts: serde_json::Map<String, serde_json::Value> = recall
        .iter()
        .filter(|(key, _)| key.starts_with("kernel_mcp_") || key.starts_with("session_search_"))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    assert_eq!(
        serde_json::Value::Object(counts),
        serde_json::json!({
            "kernel_mcp_login_count": 1,
            "kernel_mcp_login_failed_count": 1,
            "kernel_mcp_login_unavailable_count": 1,
            "session_search_count": 2,
            "session_search_hit_count": 3,
            "session_search_read_count": 1,
            "session_search_failed_count": 1,
        })
    );
}

/// Summarized test runs ride their own `agent test summaries` event at session end (counts only: never a test name or output).
#[tokio::test]
async fn test_summaries_ride_their_own_event() {
    use crate::kernel::test_runs::TestRunFact;
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    for fact in [
        TestRunFact {
            failed: 2,
            failures: 2,
            stored: true,
        },
        TestRunFact {
            failed: 0,
            failures: 0,
            stored: false,
        },
    ] {
        counters.note_test_summary(fact);
    }
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent test summaries"]
    );
    let properties: serde_json::Map<String, serde_json::Value> =
        event_properties(&fixture.mock, "agent test summaries").await[0]
            .iter()
            .filter(|(key, _)| key.starts_with("test_summary_"))
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect();
    assert_eq!(
        serde_json::Value::Object(properties),
        serde_json::json!({
            "test_summary_count": 2,
            "test_summary_failing_count": 1,
            "test_summary_failed_test_count": 2,
            "test_summary_failure_handle_count": 2,
            "test_summary_stored_count": 1,
        })
    );
}

/// Checks after edits ride their own `agent edit checks` event at session end (counts only: never a path or output).
#[tokio::test]
async fn edit_checks_ride_their_own_event() {
    use crate::kernel::edit_checks::EditCheckOutcome;
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    for outcome in [
        EditCheckOutcome::Late,
        EditCheckOutcome::Found,
        EditCheckOutcome::Clean,
        EditCheckOutcome::Skipped,
        EditCheckOutcome::Skipped,
    ] {
        counters.note_edit_check(outcome);
    }
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent edit checks"]
    );
    let properties: serde_json::Map<String, serde_json::Value> =
        event_properties(&fixture.mock, "agent edit checks").await[0]
            .iter()
            .filter(|(key, _)| key.starts_with("edit_check_"))
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect();
    assert_eq!(
        serde_json::Value::Object(properties),
        serde_json::json!({
            "edit_check_run_count": 2,
            "edit_check_found_count": 1,
            "edit_check_late_count": 1,
            "edit_check_skipped_count": 2,
            "edit_check_failed_count": 0,
        })
    );
}

/// Read-only cache lookups ride their own `agent readonly cache` event at session end (counts only: never a command or a path).
#[tokio::test]
async fn readonly_cache_ride_their_own_event() {
    use crate::kernel::command_cache::CacheLookup;
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    for (file_read, hit) in [(false, true), (false, true), (false, false), (true, true)] {
        counters.note_cache_lookup(CacheLookup { file_read, hit });
    }
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent readonly cache"]
    );
    let properties: serde_json::Map<String, serde_json::Value> =
        event_properties(&fixture.mock, "agent readonly cache").await[0]
            .iter()
            .filter(|(key, _)| key.starts_with("readonly_cache_"))
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect();
    assert_eq!(
        serde_json::Value::Object(properties),
        serde_json::json!({
            "readonly_cache_hit_count": 2,
            "readonly_cache_miss_count": 1,
            "readonly_cache_fs_read_hit_count": 1,
            "readonly_cache_fs_read_miss_count": 0,
        })
    );
}

/// Finished `rlm.hypotheses` runs ride their own `agent repl hypotheses` event at session end
/// (counts only: never a task, an approach, or a diff).
#[tokio::test]
async fn hypotheses_runs_ride_their_own_event() {
    use crate::kernel::hypotheses::HypothesesRun;
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    for (approaches, passed, winner) in [(2, 1, true), (3, 0, false)] {
        counters.note_hypotheses(HypothesesRun {
            approaches,
            passed,
            winner,
        });
    }
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent repl hypotheses"]
    );
    let properties: serde_json::Map<String, serde_json::Value> =
        event_properties(&fixture.mock, "agent repl hypotheses").await[0]
            .iter()
            .filter(|(key, _)| key.starts_with("hypotheses_"))
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect();
    assert_eq!(
        serde_json::Value::Object(properties),
        serde_json::json!({
            "hypotheses_run_count": 2,
            "hypotheses_approach_count": 5,
            "hypotheses_passed_count": 1,
            "hypotheses_no_winner_count": 1,
        })
    );
}

/// Error enrichments ride their own `agent error enrichment` event at session end (counts only: never a path, a line, or output).
#[tokio::test]
async fn error_enrichment_ride_their_own_event() {
    use crate::kernel::error_context::EnrichmentFact;
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    for fact in [
        EnrichmentFact {
            failed_commands: 1,
            locations: 2,
            skipped: 1,
            timed_out: false,
        },
        EnrichmentFact {
            failed_commands: 0,
            locations: 0,
            skipped: 3,
            timed_out: true,
        },
    ] {
        counters.note_error_enrichment(fact);
    }
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent error enrichment"]
    );
    let properties: serde_json::Map<String, serde_json::Value> =
        event_properties(&fixture.mock, "agent error enrichment").await[0]
            .iter()
            .filter(|(key, _)| key.starts_with("error_"))
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect();
    assert_eq!(
        serde_json::Value::Object(properties),
        serde_json::json!({
            "error_enrichment_count": 1,
            "error_location_count": 2,
            "error_location_skipped_count": 4,
            "error_enrichment_timeout_count": 1,
            "error_failed_command_count": 1,
        })
    );
}

/// `fs.symbol` queries ride their own `agent symbol index` event at session end (counts only: never a name or a path).
#[tokio::test]
async fn symbol_index_ride_their_own_event() {
    use crate::symbol_index::SymbolFact;
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    for fact in [
        SymbolFact {
            definitions: 1,
            references: 4,
            partial: true,
        },
        SymbolFact {
            definitions: 2,
            references: 0,
            partial: false,
        },
    ] {
        counters.note_symbol_query(fact);
    }
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent symbol index"]
    );
    let properties: serde_json::Map<String, serde_json::Value> =
        event_properties(&fixture.mock, "agent symbol index").await[0]
            .iter()
            .filter(|(key, _)| key.starts_with("symbol_"))
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect();
    assert_eq!(
        serde_json::Value::Object(properties),
        serde_json::json!({
            "symbol_query_count": 2,
            "symbol_query_partial_count": 1,
            "symbol_definition_count": 3,
            "symbol_reference_count": 4,
        })
    );
}

/// Neighbour prefetches ride their own `agent prefetch` event at session end (counts only: never a path).
#[tokio::test]
async fn prefetch_ride_their_own_event() {
    use crate::prefetch::PrefetchFact;
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    for fact in [
        PrefetchFact {
            issued: 3,
            used: 0,
            unused: 0,
            skipped: false,
        },
        PrefetchFact {
            issued: 0,
            used: 1,
            unused: 2,
            skipped: true,
        },
    ] {
        counters.note_prefetch(fact);
    }
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent prefetch"]
    );
    let properties: serde_json::Map<String, serde_json::Value> =
        event_properties(&fixture.mock, "agent prefetch").await[0]
            .iter()
            .filter(|(key, _)| key.starts_with("prefetch_"))
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect();
    assert_eq!(
        serde_json::Value::Object(properties),
        serde_json::json!({
            "prefetch_read_count": 2,
            "prefetch_issued_count": 3,
            "prefetch_used_count": 1,
            "prefetch_unused_count": 2,
            "prefetch_skipped_count": 1,
        })
    );
}

/// Previews ride their own `agent previews` event at session end, with the `output-*` reads that followed one (counts only: never a line or a pattern).
#[tokio::test]
async fn previews_ride_their_own_event() {
    use crate::kernel::spill::PreviewFact;
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    counters.note_preview_followup();
    counters.note_preview(PreviewFact {
        kept_lines: 10,
        dropped_lines: 1,
        repeats_collapsed: 1,
        noise_lines: 11,
        patterns_learned: 2,
    });
    counters.note_preview_followup();
    telemetry.end().await.unwrap();
    assert_eq!(
        fixture.mock.event_names(),
        ["agent session ended", "agent previews"]
    );
    let properties: serde_json::Map<String, serde_json::Value> =
        event_properties(&fixture.mock, "agent previews").await[0]
            .iter()
            .filter(|(key, _)| key.starts_with("preview_"))
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect();
    assert_eq!(
        serde_json::Value::Object(properties),
        serde_json::json!({
            "preview_count": 1,
            "preview_kept_line_count": 10,
            "preview_dropped_line_count": 1,
            "preview_repeat_collapsed_count": 1,
            "preview_noise_line_count": 11,
            "preview_noise_pattern_learned_count": 2,
            "preview_followup_read_count": 1,
        })
    );
}
