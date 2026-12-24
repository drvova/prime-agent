//! The live opt-out switch: nothing records while telemetry is off, the
//! switch resolves live, and a disable always lands.

use super::*;

/// A fixture whose recording seams consult a live switch the test flips:
/// the same shape [`install_session_telemetry`] installs from the wiring
/// (minus the write-path epoch tracking, which the production switch
/// registers and the zero-event-flap test exercises separately).
fn fixture_with_switch(telemetry_enabled: Arc<dyn Fn() -> bool + Send + Sync>) -> Fixture {
    let mock = std::sync::Arc::new(MockSink::new());
    let client = client_for(&mock);
    let clock = TestClock::default();
    let now: Arc<dyn Fn() -> u64 + Send + Sync> = {
        let millis = clock.millis.clone();
        Arc::new(move || millis.load(std::sync::atomic::Ordering::Relaxed))
    };
    let state = Arc::new(Mutex::new(TelemetryState {
        session_id: "0197d0a0-8f5c-7f2a-b0e3-2d7e0d2b3b1a".to_string(),
        started_at: 1_000,
        totals: SessionTotals::default(),
        active_run: None,
        tool_starts: HashMap::new(),
        telemetry_enabled: Some(RecordingSwitch::test(telemetry_enabled)),
        recording: true,
        now,
        auth_baseline: crate::auth::resolver::AuthMetrics::current(),
        meter: crate::session_engine::run_metrics::MetricsMeter::new(
            crate::session_engine::run_metrics::SpawnVisibility::Observed,
        ),
    }));
    Fixture {
        client,
        state,
        clock,
        mock,
    }
}

/// The TUI counters' rule, ported to the session surface: while telemetry
/// is off nothing counts, so turning it on later never sends what
/// happened while it was off.
#[tokio::test]
async fn off_period_session_counters_never_count() {
    let on = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let switch: Arc<dyn Fn() -> bool + Send + Sync> = {
        let on = Arc::clone(&on);
        Arc::new(move || on.load(std::sync::atomic::Ordering::Relaxed))
    };
    let fixture = fixture_with_switch(Arc::clone(&switch));
    let counters = Arc::new(SessionCounters::default());
    counters.set_telemetry_enabled(Arc::clone(&switch));
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);

    // Off: a skill use, a connector use, a kernel boot, a feature
    // outcome, and a child usage row all record nothing — the counters'
    // switch is the same live gate the engine installs at creation, so
    // the pre-install MCP/kernel window records nothing either.
    telemetry.note_skill_used();
    counters.note_mcp_connector_use();
    counters.note_kernel_bootstrap(true, true, 1_200);
    telemetry.note_feature_outcome("goal", "completed", Some("create"));
    telemetry.note_child_usage_attributed(50_208, 2_929, 0, 0, 0.008_995_7);

    // On: the same seams record again.
    on.store(true, std::sync::atomic::Ordering::Relaxed);
    telemetry.note_skill_used();
    telemetry.note_skill_used();

    telemetry.end().await.unwrap();
    let ended = &event_properties(&fixture.mock, "agent session ended").await[0];
    assert_eq!(ended["skill_use_count"], serde_json::json!(2));
    assert_eq!(
        ended["mcp_connector_use_count"],
        serde_json::json!(0),
        "the off-period connector use never counted"
    );
    assert_eq!(
        ended["rlm_child_usage_count"],
        serde_json::json!(0),
        "the off-period child usage never counted"
    );
    assert_eq!(
        ended["kernel_bootstrap_count"],
        serde_json::json!(0),
        "the off-period kernel boot never counted"
    );
    assert_eq!(
        ended["rlm_child_input_tokens"],
        serde_json::json!(0),
        "the off-period child tokens never counted"
    );
    let feature_keys: Vec<_> = ended
        .keys()
        .filter(|key| key.starts_with("feature_"))
        .collect();
    assert!(
        feature_keys.is_empty(),
        "the off-period feature outcome never counted"
    );
}

/// The run state machine stops recording while telemetry is off: a run
/// that happened in the off period never reports, and a later enable
/// sends only what the on period recorded.
#[tokio::test]
async fn off_period_run_facts_never_send() {
    let on = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let switch: Arc<dyn Fn() -> bool + Send + Sync> = {
        let on = Arc::clone(&on);
        Arc::new(move || on.load(std::sync::atomic::Ordering::Relaxed))
    };
    let fixture = fixture_with_switch(switch);
    let assistant = assistant_message();

    // A whole run while off: start, a turn, a tool call, and its end.
    fixture.clock.set(1_000);
    emit(&fixture, AgentEvent::AgentStart);
    emit(&fixture, AgentEvent::TurnStart);
    let (tool_start, tool_end) = tool_execution_event("bash", false);
    emit(&fixture, tool_start);
    emit(&fixture, tool_end);
    fixture.clock.set(1_100);
    emit(&fixture, message_end_event(assistant.clone()));
    emit(
        &fixture,
        AgentEvent::AgentEnd {
            messages: Vec::new(),
        },
    );

    // On again: the next run records normally.
    on.store(true, std::sync::atomic::Ordering::Relaxed);
    fixture.clock.set(2_000);
    emit(&fixture, AgentEvent::AgentStart);
    fixture.clock.set(2_050);
    emit(&fixture, AgentEvent::TurnStart);
    fixture.clock.set(2_100);
    emit(&fixture, message_end_event(assistant.clone()));
    fixture.clock.set(2_150);
    emit(
        &fixture,
        AgentEvent::AgentEnd {
            messages: Vec::new(),
        },
    );

    fixture.clock.set(2_200);
    let telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.end().await.unwrap();

    // One run completed: the on-period run. The off-period run never
    // existed, and its tool call never entered the session totals.
    let runs = event_properties(&fixture.mock, "agent run completed").await;
    assert_eq!(runs.len(), 1, "only the on-period run reports");
    assert_eq!(runs[0]["turn_count"], serde_json::json!(1));
    assert_eq!(runs[0]["input_tokens"], serde_json::json!(100));
    let ended = &event_properties(&fixture.mock, "agent session ended").await[0];
    assert_eq!(ended["run_count"], serde_json::json!(1));
    assert_eq!(ended["tool_call_count"], serde_json::json!(0));
}

/// The recording switch resolves live: a fresh invocation reads the
/// settings as they are now, so the turn-boundary asks (and the
/// client's flush gate) observe a mid-session opt-out or re-enable the
/// moment it is saved. The events between boundaries deliberately use
/// the boundary cache; this proves only the raw switch has no cache of
/// its own.
#[test]
fn recording_switch_flips_immediately_with_the_settings() {
    let _env = CleanTelemetryEnv::default();
    let dir = tempfile::tempdir().unwrap();
    let agent_dir = dir.path().join("agent");
    let mut settings = crate::settings::SettingsManager::create(dir.path(), &agent_dir);
    settings.set_telemetry_enabled(true).unwrap();
    let switch = telemetry_enabled_switch(dir.path(), &agent_dir);
    assert!((switch.enabled)(), "on in settings records");

    // The off lands without a cache window: nothing the seams ask
    // after the flip may still see the pre-flip answer.
    settings.set_telemetry_enabled(false).unwrap();
    assert!(!(switch.enabled)(), "the off applies immediately");

    // The re-enable lands the same way.
    settings.set_telemetry_enabled(true).unwrap();
    assert!((switch.enabled)(), "the on applies immediately too");
}

/// The opt-out is the settings write itself: no telemetry state can
/// block it. A squatted (unwritable) install-id state — which used to
/// fail the command — never holds the disable hostage, and the opt-out
/// never touches (or mints) the state file.
#[test]
fn a_disable_lands_even_when_the_telemetry_state_is_unusable() {
    let _env = CleanTelemetryEnv::default();
    let dir = tempfile::tempdir().unwrap();
    let agent_dir = dir.path().join("agent");
    let mut settings = crate::settings::SettingsManager::create(dir.path(), &agent_dir);
    settings.set_telemetry_enabled(true).unwrap();
    // The state path is unusable: a directory squats it (no create or
    // rename could ever land there, for any user).
    std::fs::create_dir_all(agent_dir.join("telemetry.json")).unwrap();

    super::set_telemetry_enabled_text(&mut settings, &agent_dir, false).unwrap();
    assert!(
        !crate::settings::SettingsManager::create(dir.path(), &agent_dir).get_telemetry_enabled(),
        "the disable lands regardless of the telemetry state"
    );
    super::set_telemetry_enabled_text(&mut settings, &agent_dir, true).unwrap();
    assert!(
        crate::settings::SettingsManager::create(dir.path(), &agent_dir).get_telemetry_enabled(),
        "the re-enable lands the same way"
    );
}

/// Opting out never mints an identity: a fresh installation with no
/// install-id state disables without creating `telemetry.json`.
#[test]
fn a_disable_on_a_fresh_install_never_mints_the_install_id() {
    let _env = CleanTelemetryEnv::default();
    let dir = tempfile::tempdir().unwrap();
    let agent_dir = dir.path().join("agent");
    std::fs::create_dir_all(&agent_dir).unwrap();
    let mut settings = crate::settings::SettingsManager::create(dir.path(), &agent_dir);

    super::set_telemetry_enabled_text(&mut settings, &agent_dir, false).unwrap();

    assert!(
        !crate::settings::SettingsManager::create(dir.path(), &agent_dir).get_telemetry_enabled(),
        "the opt-out lands"
    );
    assert!(
        !agent_dir.join("telemetry.json").exists(),
        "the opt-out never creates the install-id state"
    );
}

/// A run active when telemetry goes off is severed, not merged: its
/// `AgentEnd` and the next run's `AgentStart` happen in the off period,
/// and the next on-period run starts clean with only its own facts.
#[tokio::test]
async fn a_run_active_when_telemetry_turns_off_is_severed_not_merged() {
    let on = Arc::new(std::sync::atomic::AtomicBool::new(true));
    let switch: Arc<dyn Fn() -> bool + Send + Sync> = {
        let on = Arc::clone(&on);
        Arc::new(move || on.load(std::sync::atomic::Ordering::Relaxed))
    };
    let fixture = fixture_with_switch(switch);
    let assistant = assistant_message();

    // Run 1 starts while on: one turn, one tool call in flight.
    fixture.clock.set(1_000);
    emit(&fixture, AgentEvent::AgentStart);
    fixture.clock.set(1_050);
    emit(&fixture, AgentEvent::TurnStart);
    let (tool_start, _tool_end) = tool_execution_event("bash", false);
    emit(&fixture, tool_start);
    fixture.clock.set(1_100);
    emit(&fixture, message_end_event(assistant.clone()));

    // Telemetry goes off: run 1's tool end, its end, and the next
    // run's start all happen in the off period.
    on.store(false, std::sync::atomic::Ordering::Relaxed);
    fixture.clock.set(1_200);
    let (_tool_start2, tool_end) = tool_execution_event("bash", false);
    emit(&fixture, tool_end);
    emit(
        &fixture,
        AgentEvent::AgentEnd {
            messages: Vec::new(),
        },
    );
    fixture.clock.set(1_300);
    emit(&fixture, AgentEvent::AgentStart);

    // Back on: the next run reports only its own window.
    on.store(true, std::sync::atomic::Ordering::Relaxed);
    fixture.clock.set(2_000);
    emit(&fixture, AgentEvent::AgentStart);
    fixture.clock.set(2_050);
    emit(&fixture, AgentEvent::TurnStart);
    fixture.clock.set(2_100);
    emit(&fixture, message_end_event(assistant.clone()));
    fixture.clock.set(2_150);
    emit(
        &fixture,
        AgentEvent::AgentEnd {
            messages: Vec::new(),
        },
    );

    fixture.clock.set(2_200);
    let telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.end().await.unwrap();

    let runs = event_properties(&fixture.mock, "agent run completed").await;
    assert_eq!(runs.len(), 1, "only the on-period run reports");
    assert_eq!(runs[0]["turn_count"], serde_json::json!(1));
    assert_eq!(
        runs[0]["duration_ms"],
        serde_json::json!(150),
        "the severed run never merges: the duration stays in run 2's window"
    );
    let ended = &event_properties(&fixture.mock, "agent session ended").await[0];
    assert_eq!(ended["run_count"], serde_json::json!(1));
    assert_eq!(
        ended["tool_call_count"],
        serde_json::json!(0),
        "the off-period tool end never counts"
    );
}
