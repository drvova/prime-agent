//! Session telemetry: the agent-event state machine behind the session
//! events `agent started`, `agent run completed` (one per user turn, every
//! per-call fact folded into it as aggregates), and `agent session ended`
//! (with the per-session counters); the TUI client reports `agent command
//! used`. Behavioral port of the TS `installAgentTelemetry` subscriber
//! (`packages/coding-agent/src/core/telemetry.ts`) plus the #2117 v2
//! enrichment.
//!
//! Divergence from the TS state machine, documented: the TS subscriber tracks
//! `turnActionActive` because the TS session loop can span several agent runs
//! inside one queued turn action. The Rust loop pairs every `AgentStart` with
//! exactly one `AgentEnd` per admitted run, so one run == one
//! `AgentStart..AgentEnd` window and no turn-action tracking is needed.
//! A retried turn re-enters the loop, so each retry attempt is its own
//! window: the failed window reports the error occurrence, the retry
//! window reports the recovery.
//!
//! Privacy contract: this module emits counter/duration/category facts only —
//! never prompt text, model output, tool arguments or results. Failed
//! model calls classify through [`super::error_classify`]: only fixed
//! diagnostics and reviewed fixed strings ride events.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use pa_agent::agent::Subscription;
use pa_agent::types::{AssistantMessage, StopReason, Usage};
use pa_telemetry::{
    base_properties, RunTrigger, TelemetryClient, TelemetryClientConfig, ToolCategory,
};
use serde_json::Value;

use super::run_metrics::{MetricsMeter, SpawnVisibility};

mod track;
pub use track::{
    track_catalog_refresh, track_compaction_abort_declared, track_daemon_event_summary,
    track_deleted_child_usage_captured, track_deprecated_alias_used,
    track_interrupted_calls_reported, track_model_refused, track_provider_oauth_login,
    track_session_crashed, track_sessions_exported, track_sessions_imported,
    track_subagent_slots_queued, track_transcripts_imported, track_webhooks_delivered,
    track_worker_adoption, track_worker_children_closed, DaemonKind, OAuthLoginSurface,
};

mod classify;
pub use classify::provider_category;

mod capability_counts;
use capability_counts::CapabilityCounts;

mod bash_quiet;
mod builtin_shell;
mod call_refusals;
mod edit_checks;
mod edit_matches;
mod elevated_commands;
mod error_enrichment;
mod hypotheses;
mod prefetch;
mod previews;
mod readonly_cache;
mod rizin;
mod secret_masks;
mod symbol_index;
mod test_summaries;

mod status;
use classify::model_category;
pub use status::{
    set_telemetry_enabled_text, telemetry_endpoint, telemetry_status_text, telemetry_switch,
    TelemetrySwitch, TELEMETRY_SWITCH_VARS,
};

mod counters;
mod run;
use run::{finalize_run, handle_event};
mod session;

#[cfg(test)]
mod tests;

pub const EXECUTION_MODE_UNKNOWN: &str = "unknown";

/// Telemetry wiring supplied by the composition root (`SessionEngineConfig`).
/// `None` telemetry (opt-out) installs nothing.
/// A session's live opt-out switch: the enabled answer the recording
/// The recording seams ask the switch at turn boundaries (run and turn
/// starts) and cache the answer for the events in between: a mid-turn
/// opt-out is observed at the next boundary, and the client's flush
/// drops everything queued while the switch is off.
#[derive(Clone)]
pub struct RecordingSwitch {
    /// Env-then-settings resolution, asked live at the turn boundaries:
    /// false means telemetry is off right now.
    pub enabled: Arc<dyn Fn() -> bool + Send + Sync>,
}

impl RecordingSwitch {
    /// A plain switch for the seams: recording gates live on `enabled`
    /// at the turn boundaries.
    #[must_use]
    pub fn test(enabled: Arc<dyn Fn() -> bool + Send + Sync>) -> Self {
        Self { enabled }
    }
}

pub struct TelemetryWiring {
    /// The shared client (base properties are stamped here, per event).
    pub client: TelemetryClient,
    pub execution_mode: Option<String>,
    /// Injectable clock (millis since epoch); defaults to system time.
    pub now: Option<Arc<dyn Fn() -> u64 + Send + Sync>>,
    /// The live opt-out switch the recording seams consult at the turn
    /// boundaries: while it answers false there, the run state machine
    /// severs and nothing records until the next boundary, and the
    /// client drops captures queued while the switch is off. `None` is
    /// always on (tests and one-shot paths).
    pub telemetry_enabled: Option<RecordingSwitch>,
}

/// Installed session telemetry: the subscription plus the state the live
/// agent events feed; finalizes the session on `end()`.
pub struct SessionTelemetry {
    client: TelemetryClient,
    state: Arc<Mutex<TelemetryState>>,
    execution_mode: String,
    counters: Arc<SessionCounters>,
    /// `end()` runs exactly once (session close and later kill/shutdown
    /// paths may both reach it; only the first emits the ended event).
    ended: std::sync::atomic::AtomicBool,
    /// The agent's session id: the provider layer counts its Responses transport choices under
    /// it (`agent responses transport`).
    agent_session_id: Option<String>,
    _subscription: Option<Subscription>,
}

impl SessionTelemetry {
    /// A handle with no live subscription, for tests driving the state machine directly.
    #[cfg(test)]
    pub(crate) fn detached(
        client: TelemetryClient,
        state: Arc<Mutex<TelemetryState>>,
        execution_mode: String,
    ) -> Self {
        Self {
            client,
            state,
            execution_mode,
            counters: Arc::default(),
            ended: std::sync::atomic::AtomicBool::new(false),
            agent_session_id: None,
            _subscription: None,
        }
    }
}

/// Everything the subscriber accumulates. One mutex: the agent delivers events
/// serially, but the tracker is also fed from compaction call sites outside
/// the event stream.
pub(crate) struct TelemetryState {
    session_id: String,
    started_at: u64,
    totals: SessionTotals,
    active_run: Option<ActiveRun>,
    tool_starts: HashMap<String, u64>,
    /// The live opt-out switch from the wiring: asked at the turn
    /// boundaries, never per event.
    telemetry_enabled: Option<RecordingSwitch>,
    /// The cached switch answer from the last turn boundary. Recording
    /// on any other event consults only this flag, so a streaming delta
    /// never re-reads and re-parses the settings file.
    recording: bool,
    now: Arc<dyn Fn() -> u64 + Send + Sync>,
    /// The process-wide request-auth resolver counters at the start of the
    /// session's recorded window: `agent session ended` folds the delta
    /// (one daemon worker process serves one session). A boundary that
    /// observes an off period moves it forward, so the off window's
    /// exchanges never ride a later event.
    auth_baseline: crate::auth::resolver::AuthMetrics,
    /// The per-run harness metrics (`super::run_metrics`), fed only while a
    /// run is active; its cache baseline spans runs.
    meter: MetricsMeter,
}

/// Is recording on right now? `None` (tests, one-shot paths) is always
/// on; a set switch answers live. Called from under the state lock, so
/// the switch itself must never lock the telemetry state.
fn recording_on(state: &TelemetryState) -> bool {
    state
        .telemetry_enabled
        .as_ref()
        .is_none_or(|telemetry_switch| (telemetry_switch.enabled)())
}

/// While telemetry is off, the active run (if any) is severed: dropped
/// without emitting, together with its in-flight tables. The switch is
/// asked at the turn boundaries, so a run that spans an opt-out never
/// completes after the boundary that observes the off period — neither
/// its facts nor the off window's timing ride a later event.
fn sever_off_period_run(state: &mut TelemetryState) {
    state.active_run = None;
    state.tool_starts.clear();
    // The off window's requests are unseen: no baseline survives it.
    state.meter = MetricsMeter::new(SpawnVisibility::Observed);
}

/// One turn boundary (a run or turn start): ask the live switch, cache
/// the answer for the events until the next boundary, and cut the run
/// when the switch says off. Between boundaries nothing re-reads the
/// settings file — the client's flush drops everything queued while the
/// switch is off, which covers a mid-turn opt-out.
fn observe_turn_boundary(state: &mut TelemetryState) {
    let was_recording = state.recording;
    state.recording = recording_on(state);
    if !state.recording {
        sever_off_period_run(state);
    }
    if !(was_recording && state.recording) {
        state.auth_baseline = crate::auth::resolver::AuthMetrics::current();
    }
}

#[derive(Default)]
struct SessionTotals {
    run_count: u64,
    successful_run_count: u64,
    failed_run_count: u64,
    aborted_run_count: u64,
    prompt_count: u64,
    tool_call_count: u64,
    compaction_count: u64,
    retry_count: u64,
    model_error_count: u64,
    usage: UsageTotals,
}

#[derive(Default)]
struct UsageTotals {
    input: u64,
    output: u64,
    cache_read: u64,
    cache_write: u64,
    total_tokens: u64,
    model_call_count: u64,
}

impl UsageTotals {
    fn add(&mut self, usage: &Usage) {
        self.input += usage.input;
        self.output += usage.output;
        self.cache_read += usage.cache_read;
        self.cache_write += usage.cache_write;
        self.total_tokens += usage.total_tokens;
        self.model_call_count += 1;
    }

    fn merge(&mut self, other: &UsageTotals) {
        self.input += other.input;
        self.output += other.output;
        self.cache_read += other.cache_read;
        self.cache_write += other.cache_write;
        self.total_tokens += other.total_tokens;
        self.model_call_count += other.model_call_count;
    }
}

#[expect(
    clippy::struct_excessive_bools,
    reason = "the run's lifecycle flags are independent (ended, retry pending, trigger pending, usage complete)"
)]
struct ActiveRun {
    started_at: u64,
    /// `AgentEnd` fired but not finalized yet: the post-run compaction drain
    /// still counts into it (finalizes at the next `AgentStart` or session end).
    ended: bool,
    /// Wall time of `AgentEnd`: the run's duration freezes here; deferring
    /// the finalize must not stretch it across the idle gap.
    ended_at: Option<u64>,
    first_turn_started_at: Option<u64>,
    first_model_event_ms: Option<u64>,
    visible_ttft_ms: Option<u64>,
    current_turn_started_at: Option<u64>,
    model_latency_ms: u64,
    max_model_latency_ms: u64,
    turn_count: u64,
    tool_call_count: u64,
    tool_error_count: u64,
    compaction_count: u64,
    retry_count: u64,
    usage: UsageTotals,
    last_assistant: Option<AssistantMessage>,
    /// An auto-retry started after this run's
    /// failed attempt, or an output-limit continuation after its cut reply:
    /// the next attempt's `AgentStart` continues this run instead of
    /// starting a new one (TS: one run per turn, retries counted in
    /// `retry_count`).
    retry_pending: bool,
    // v2 (#2117) per-run tracking:
    /// The run's uuid.
    run_id: String,
    /// 1-based ordinal of this run in the session.
    run_index: u64,
    /// The trigger is still undecided: a prompt-run emits its user
    /// `MessageStart` right after `AgentStart`; a continuation-run goes
    /// straight to model events.
    trigger_pending: bool,
    trigger: RunTrigger,
    first_reasoning_ms: Option<u64>,
    run_to_first_text_ms: Option<u64>,
    /// Sum of tool execution durations (the `tool` timing stage).
    tool_duration_ms: u64,
    /// Sum of auto-retry delays (the `retry_wait` timing stage).
    retry_wait_ms: u64,
    /// The largest gap between consecutive model stream events.
    max_stream_gap_ms: Option<u64>,
    last_stream_event_at: Option<u64>,
    successful_model_call_count: u64,
    /// False once a model call ended in an error (#2117: pending or
    /// failed calls make usage incomplete).
    usage_complete: bool,
    /// Summed usage cost in USD (estimated; null when incomplete or
    /// pricing was unknown - the conservative direction).
    cost_usd: f64,
    /// Each model call's latency (the p50 on the run event).
    model_latencies: Vec<u64>,
    /// Failed model calls in the run (every retried attempt included).
    model_error_count: u64,
    /// Failed model calls by TS `error_category`.
    error_category_counts: std::collections::BTreeMap<&'static str, u64>,
    /// Summed compaction durations inside the run.
    compaction_duration_ms: u64,
    /// Compactions inside the run that stood a stub in for the removed turns
    /// (`compaction.strategy: "stub"`).
    stub_compaction_count: u64,
    /// Background compactions inside the run (`compaction.backgroundPercent`).
    background_compactions: BackgroundCompactionCounts,
    /// Compaction summaries inside the run that ran on the default fast model
    /// (`auxiliaryModel` unset: `super::auxiliary_model::AuxiliaryChoice::Fast`).
    fast_model_summary_count: u64,
    /// Compaction summaries the provider's own compaction wrote.
    native_compaction_count: u64,
    /// Per-tool aggregates, keyed by the fixed tool category (built-in
    /// tools by name, every MCP and custom tool folded into `mcp` /
    /// `custom`: no raw tool names leave the machine).
    tool_summary: HashMap<ToolCategory, ToolCategoryStats>,
    /// The stream loop guard's interventions in the run.
    loop_guard: LoopGuardCounts,
    /// The run's loop requests that changed bytes inside the previous
    /// request's prefix (compaction included), and the previous requests'
    /// bytes they did not keep (`session_engine::cache_prefix`).
    cache_prefix_breaks: u64,
    cache_prefix_break_bytes: u64,
}

/// One run's stream loop guard interventions (`session_engine::loop_guard`).
#[derive(Debug, Default)]
struct LoopGuardCounts {
    /// Model calls the guard cut for repeating themselves.
    trips: u64,
    /// Retries started after such a cut.
    retries: u64,
    /// Tool results that carried the repeated-call nudge.
    tool_repeat_nudges: u64,
}

/// One tool category's per-run aggregates.
#[derive(Debug, Default)]
struct ToolCategoryStats {
    calls: u64,
    failures: u64,
    duration_ms: u64,
    max_duration_ms: u64,
}

/// Per-session counters for the frequent per-occurrence facts that ride
/// `agent session ended` instead of their own events (skill invocations,
/// MCP connector use, kernel boots, RLM child usage, feature outcomes).
/// Shared with the engine seams that report them.
#[derive(Default)]
pub struct SessionCounters {
    inner: Mutex<CounterValues>,
    /// The live opt-out switch, installed by the engine at the counters'
    /// creation, before the MCP and kernel seams that count into them
    /// capture their handles. While it answers false the counters stop
    /// recording, so a later enable never sends what happened while
    /// telemetry was off (the TUI counters' rule). `None` (the default,
    /// used by tests and one-shot paths) is always on.
    telemetry_enabled: std::sync::OnceLock<Arc<dyn Fn() -> bool + Send + Sync>>,
}

/// `agent_message.wait` outcomes for one session (counts only).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
struct AgentMessageWaitCounts {
    message: u64,
    timeout: u64,
    cycle: u64,
    no_sender: u64,
}

#[derive(Default)]
struct CounterValues {
    skill_use_count: u64,
    mcp_connector_use_count: u64,
    kernel_bootstrap_count: u64,
    kernel_bootstrap_cold_count: u64,
    kernel_bootstrap_failed_count: u64,
    kernel_bootstrap_max_ms: u64,
    rlm_child_usage_count: u64,
    rlm_child_input_tokens: u64,
    rlm_child_output_tokens: u64,
    rlm_child_cache_read_tokens: u64,
    rlm_child_cache_write_tokens: u64,
    rlm_child_cost: f64,
    web_search_count: u64,
    web_search_failed_count: u64,
    web_search_fallback_count: u64,
    web_search_keyless_count: u64,
    web_search_result_count: u64,
    web_search_max_ms: u64,
    /// Requests whose view thinned aged tool results, the results thinned
    /// across them, and the characters (and chars/4 tokens) not re-sent.
    context_thinned_request_count: u64,
    context_thinned_result_count: u64,
    context_thinned_chars_saved: u64,
    context_thinned_tokens_saved: u64,
    cache_warm_sent_count: u64,
    cache_warm_skipped_count: u64,
    cache_warm_cost_usd: f64,
    /// Subdirectory context files appended to the conversation (`session_engine::nested_context`).
    nested_context_file_count: u64,
    /// Net prompt-cache saving over the session's real requests: what the
    /// cache reads saved against uncached input, less the write premium.
    cache_savings_usd: f64,
    /// `feature_<name>_<outcome>_count` over the fixed feature vocabulary.
    feature_outcomes: std::collections::BTreeMap<String, u64>,
    /// Every kernel capability's adoption counts, by the catalog property they report as (the
    /// capability rule files in pa-telemetry): one generic counter for every capability event.
    capabilities: CapabilityCounts,
    /// The `agent goal verification` counters.
    goal: GoalVerificationCounts,
    /// The provider layer's Responses transport counts, reported by `agent responses transport`.
    responses_transport: pa_ai::responses_transport::ResponsesTransportCounts,
    /// The worker process's endpoint discovery counts, reported by `agent endpoint discovery`.
    endpoint_discovery: pa_ai::responses_transport::DiscoveryCounts,
    /// Recorded assistant calls by billing mode (only the calls count), reported by
    /// `agent billing modes`.
    billing_modes: pa_types::billing::BillingSplit,
    /// `agent_message.send` deliveries the per-sender rate bucket or a receiver's wake budget
    /// refused, reported by `agent messages`.
    agent_message_refusals: super::agent_messaging::AgentMessageRefusals,
    /// `agent_message.wait` outcomes, reported by `agent message waits`.
    agent_message_waits: AgentMessageWaitCounts,
    /// Failed cells and commands given their error locations' source lines,
    /// reported by `agent error enrichment`.
    error_enrichment: error_enrichment::ErrorEnrichmentCounts,
}

/// One goal verification or budget fact, counted into `agent goal verification`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GoalTelemetryFact {
    /// A `check` command ran.
    CheckRun,
    /// A `check` command ran and failed.
    CheckFailed,
    /// A failed `check` was not rerun over an unchanged workspace.
    CheckSkipped,
    /// A judge call ran.
    JudgeCall,
    /// A judge answered NOT MET (or cited no verifiable evidence).
    JudgeNotMet,
    /// The token budget stopped the goal.
    TokenBudgetStop,
    /// The dollar cap stopped the goal.
    CostBudgetStop,
}

/// One event worker fact, counted into `agent event workers` (counts only: never a brief, a
/// payload, or an answer).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EventWorkerFact {
    /// A local worker ran (whatever it came to).
    RanLocal,
    /// A web worker ran (whatever it came to).
    RanWeb,
    /// A worktree worker ran (whatever it came to).
    RanWorktree,
    /// A worktree worker left a patch in its worktree.
    PatchProduced,
    /// A worker that ran failed, was stopped, or timed out.
    Failed,
    /// A worker's spawn was refused (the depth bound, a closed session).
    Refused,
    /// An event was dropped: its subscription's worker was busy and its lane full.
    Dropped,
    /// A worker that ran was stopped by a spending cap (`costLimits`).
    CostRefused,
}

/// One `/better` fact, counted into `agent better prompt`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BetterTelemetryFact {
    /// A run started.
    Run,
    Completed,
    Cancelled,
    Failed,
    /// The user sent an inserted rewrite as is.
    SentAsIs,
    /// The user sent an inserted rewrite after editing it.
    Edited,
    /// The user never sent an inserted rewrite (or replaced most of it).
    Discarded,
    /// A brief-mode run started (`better(mode="brief")`, `rlm.spawn(better=True)`).
    BriefRun,
    /// A brief-mode run found nothing to fix.
    BriefUnchanged,
    /// A verification found unresolved references and ran a refine pass.
    VerificationPass,
    /// An acceptance-check round started at a run's end.
    CheckRound,
    /// One acceptance check of a round passed.
    CheckPassed,
    /// One acceptance check of a round failed.
    CheckFailed,
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
struct GoalVerificationCounts {
    check_runs: u64,
    check_failures: u64,
    check_skips: u64,
    judge_calls: u64,
    judge_not_met: u64,
    token_budget_stops: u64,
    cost_budget_stops: u64,
}

/// Skills present at session start (adoption counts on `agent started`).
pub struct SkillCounts {
    pub skill_count: usize,
    pub scheme_skill_count: usize,
}

/// Install the telemetry subscriber on an agent and emit `agent started`.
///
/// # Errors
///
/// The current implementation never returns `Err`.
///
/// # Panics
///
/// Panics if the telemetry state mutex is poisoned.
pub async fn install_session_telemetry(
    agent: &Arc<pa_agent::agent::Agent>,
    wiring: &TelemetryWiring,
    skill_counts: Option<SkillCounts>,
    counters: Arc<SessionCounters>,
) -> anyhow::Result<SessionTelemetry> {
    let execution_mode = wiring
        .execution_mode
        .clone()
        .unwrap_or_else(|| EXECUTION_MODE_UNKNOWN.to_string());
    let now = wiring.now.clone().unwrap_or_else(|| Arc::new(now_millis));
    let client = wiring.client.clone();
    let state = Arc::new(Mutex::new(TelemetryState {
        session_id: uuid(),
        started_at: now(),
        totals: SessionTotals::default(),
        active_run: None,
        tool_starts: HashMap::new(),
        telemetry_enabled: wiring.telemetry_enabled.clone(),
        recording: true,
        now,
        auth_baseline: crate::auth::resolver::AuthMetrics::current(),
        meter: MetricsMeter::new(SpawnVisibility::Observed),
    }));
    // The counters arrive already gated: the engine installs the same
    // live switch on them at creation (the MCP and kernel seams count
    // long before this install runs), so nothing counts while telemetry
    // is off in any window.

    let subscriber_state = Arc::clone(&state);
    let subscriber_client = client.clone();
    let subscriber_mode = execution_mode.clone();
    let subscription = agent
        .subscribe(move |event, _signal| {
            let state = Arc::clone(&subscriber_state);
            let client = subscriber_client.clone();
            let execution_mode = subscriber_mode.clone();
            Box::pin(async move {
                handle_event(&client, &execution_mode, &state, event);
                Ok(())
            })
        })
        .await;

    let mut properties = base_properties(&execution_mode);
    {
        let state = state.lock().expect("telemetry state poisoned");
        properties.set("session_id", Value::from(state.session_id.as_str()));
        if let Some(counts) = skill_counts {
            properties.set("skill_count", Value::from(counts.skill_count as u64));
            properties.set(
                "scheme_skill_count",
                Value::from(counts.scheme_skill_count as u64),
            );
        }
    }
    client.track("agent started", properties);
    Ok(SessionTelemetry {
        client,
        state,
        execution_mode,
        counters,
        ended: std::sync::atomic::AtomicBool::new(false),
        agent_session_id: agent.session_id().map(str::to_string),
        _subscription: Some(subscription),
    })
}

/// A run's background compactions: summaries started ahead of the threshold,
/// adopted by the compaction that came due, and thrown away.
#[derive(Debug, Default)]
struct BackgroundCompactionCounts {
    started: u64,
    used: u64,
    discarded: u64,
    idle: u64,
}

/// Build the product telemetry client from settings: the Prime Intellect
/// analytics sink (the TS endpoint and wire format; none in debug builds,
/// see [`telemetry_endpoint`]) plus the local JSONL transparency mirror
/// (default on, `telemetry.localMirror` disables it), behind the live
/// [`telemetry_switch`] re-read before every delivery pass. Never fails: a
/// broken install id falls back to a no-op client (TS parity: capture
/// disables itself when the installation identity cannot be created).
pub fn build_client(
    settings: &crate::settings::SettingsManager,
    agent_dir: &std::path::Path,
) -> TelemetryClient {
    let mut config = TelemetryClientConfig::new("disabled");
    let install_id = pa_telemetry::install_id(agent_dir);
    match install_id {
        Ok(id) => {
            config.install_id = id;
            let mut sinks: Vec<Arc<dyn pa_telemetry::TelemetrySink>> = Vec::new();
            if let Some(endpoint) = telemetry_endpoint() {
                sinks.push(Arc::new(pa_telemetry::AnalyticsSink::with_http_builder(
                    endpoint,
                    pa_ai::utils::tls::http_client_builder(),
                )));
            }
            let local_mirror = settings
                .settings()
                .telemetry
                .as_ref()
                .and_then(|telemetry| telemetry.local_mirror)
                .unwrap_or(true);
            if local_mirror {
                sinks.push(Arc::new(pa_telemetry::FileSink::new(agent_dir)));
            }
            config.sinks = sinks;
            // `/telemetry off` (or a settings edit) applies to running
            // clients at their next delivery pass, no restart needed.
            let settings = settings.reopen();
            config.enabled = Some(Arc::new(move || {
                telemetry_switch(&settings.reopen()).enabled()
            }));
        }
        Err(error) => {
            tracing::warn!(error = %error, "telemetry install id unavailable; telemetry disabled");
            config.sinks = vec![Arc::new(pa_telemetry::NoopSink)];
        }
    }
    TelemetryClient::spawn(config).unwrap_or_else(|error| {
        // No runtime on this thread: an inert client whose tracks are
        // counted as dropped. Telemetry must never fail the session.
        tracing::warn!(error = %error, "telemetry worker unavailable; events will drop");
        TelemetryClient::inert()
    })
}

/// The recording seams' live opt-out switch: the same env-then-settings
/// resolution the delivery pass applies ([`telemetry_switch`]), resolved
/// live at the turn boundaries: an off (or an on) applies to the
/// recording seams at the next boundary, exactly like the client's
/// delivery gate applies it at the flush.
#[must_use]
pub fn telemetry_enabled_switch(
    cwd: &std::path::Path,
    agent_dir: &std::path::Path,
) -> RecordingSwitch {
    let settings = crate::settings::SettingsManager::create(cwd, agent_dir);
    RecordingSwitch {
        enabled: Arc::new(move || telemetry_switch(&settings.reopen()).enabled()),
    }
}

fn uuid() -> String {
    uuid::Uuid::new_v4().to_string()
}

fn now_millis() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or_default(|duration| duration.as_millis() as u64)
}
