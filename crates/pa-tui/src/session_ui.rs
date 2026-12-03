//! Live per-session UI state for the interactive loop: the daemon-client
//! side of one attached session — prompt submission, slash commands, streamed
//! event application, and session switching. Rendering itself lives in the
//! view crate modules; this module only decides what the view shows.

mod apply;
mod auth;
mod bash;
mod better;
mod changes;
mod commands;
mod context;
mod factory;
mod heartbeats;
mod keys;
mod lifecycle;
mod model_picker;
mod notes;
mod panels;
mod prompt;
mod queue;
mod recent_models;
mod sessions_fork;
mod settings;
mod share;
mod stream;
mod transcript_search;
mod usage;
mod window;
pub(crate) use window::TranscriptPageNote;

pub(crate) use apply::CompactionAbortNote;
use auth::{McpAuthIntent, PendingModelSignIn, SetModelOutcome};
pub(crate) use bash::BashActivityUpdate;
use bash::{ResyncBash, SideBashRun};
pub(crate) use context::ContextUpdate;
pub(crate) use factory::FactoryUpdate;
use heartbeats::paused_heartbeat_count;
pub(crate) use heartbeats::HeartbeatsUpdate;
/// The opening phase's echo gate (run.rs): the fresh-state projection of
/// `handle_key`'s keymap-aware ladder — a claimed key queues behind the
/// session open instead of echoing into the editor.
pub(crate) use keys::opening_echo_key_claimed;
use keys::SelectionAutoScroll;
pub(crate) use lifecycle::StatsUpdate;
pub(crate) use model_picker::picker_viewport_rows;
pub(crate) use model_picker::ModelCatalogUpdate;
pub(crate) use model_picker::ThinkingCycleNote;
pub(crate) use notes::{AnthropicWarningMarker, TakeoverMoment};
use panels::pop_superseded_attempt_row;
pub(crate) use panels::ActivityUpdates;
use prompt::PromptOrder;
pub(crate) use prompt::PromptSubmitNote;
pub(crate) use prompt::SubmitBehavior;
#[cfg(test)]
pub(crate) use recent_models::report_recent_model_used;
pub(crate) use sessions_fork::NewSessionId;
use sessions_fork::{create_session, terminal_columns, CreateTarget};
use settings::PendingConfirm;
pub(crate) use settings::ReloadNote;
pub(crate) use share::{ShareNote, TracesUploadNote, UpdateNote};
use share::{ShareRun, TraceUploadAllRun, TracesLoginIntent};
use stream::already_running_warning;
pub(crate) use stream::resume_hint_from_stats;
use stream::streaming_tray_hint;
use stream::LoaderTokenTracker;
use stream::SpeedStats;
pub(crate) use usage::UsageUpdate;

use std::collections::{BTreeMap, HashSet};
use std::path::PathBuf;

use anyhow::{anyhow, Context, Result};
use pa_types::daemon::{CycleDirection, DaemonCommand};
use pa_types::slash_commands::{SlashCommandExecution, SlashCommandRegistry};
use serde_json::{Map, Value};

use crate::bash_view::{BashView, BashViewAction};
use crate::chat::{
    ChatEntry, CompactionReason, CompactionState, MessageBlock, RetryState, StatusKind,
    ToolResultView, WorkingState,
};
use crate::choice_picker::{ChoicePickerAction, ChoicePurpose};
use crate::click_dispatch::PressedClick;
use crate::daemon_client::{DaemonClient, DaemonClientEvent};
use crate::daemon_reconnect::RecoveryKind;
use crate::effort_picker;
use crate::export_share::{self, GhAuthStatus, GistOutcome};
use crate::goal_surface::{format_goal_status, tray_goal_label, GoalPanel, GoalView};
use crate::heartbeats_picker::{
    parse_heartbeats, scope_heartbeats, sort_heartbeats, HeartbeatAction, HeartbeatEntry,
    HeartbeatsPicker, HeartbeatsPickerAction,
};
use crate::image_load::LoadedImage;
use crate::image_markers::{
    collect_marked_images, evict_images_to_budget, format_image_marker, image_marker_ids,
};
use crate::info_commands;
use crate::info_panel::{InfoContent, InfoPanelAction};
use crate::interactive::{InteractiveOptions, ModelSelection, SessionSelection};
use crate::keys::key_event_to_id;
use crate::model_picker::{
    CurrentModel, ModelPicker, ModelPickerAction, ModelPickerOptions, ModelSelectionApplied,
};
use crate::prompt_stash::PromptStash;
use crate::provider_auth::{AuthSelectorAction, AuthSelectorKind};
use crate::queued::{QueueBrowseDirection, QueueLane};
use crate::snapshot::{
    assistant_message_parts, attach_data_from_response, event_to_update, reconstruct, TurnUpdate,
};
use crate::tree_selector::{TreeSelector, TreeSelectorAction};
use crate::user_message_selector::{UserMessageSelector, UserMessageSelectorAction};
use crate::view::{AgentView, ShareLoader};

use crossterm::event::KeyEvent;
use std::time::{Duration, Instant};
use tokio::sync::mpsc;

/// Cap on any daemon request awaited on the key-handling path: the UI
/// loop must stay responsive to Ctrl+C while a submission travels.
const UI_REQUEST_TIMEOUT_MS: u64 = 10_000;

/// Cap on the detach request during the exit path: the client must exit
/// promptly even when the worker socket is wedged.
const EXIT_DETACH_TIMEOUT_MS: u64 = 600;
/// Cap on the exit-path session-stats fetch: best-effort like the detach,
/// never able to hold the exit open.
const EXIT_STATS_TIMEOUT_MS: u64 = 500;

/// Ban-risk warning a completed Anthropic subscription login shows once
/// per session; the settings toggle `warnings.anthropicExtraUsage` gates it.
const ANTHROPIC_SUBSCRIPTION_AUTH_WARNING: &str = "Anthropic subscription auth is active. Usage draws from your plan limits, but Prime Agent identifies as Claude Code and this may violate Anthropic's terms — your account can be restricted or banned. An Anthropic API key avoids the risk. Manage usage at https://claude.ai/settings/usage.";

/// A landed `get_commands` refresh: the session's `skill:` commands for
/// the autocomplete provider; an older refresh never applies.
pub(crate) struct CommandCatalogUpdate {
    pub epoch: u64,
    pub skill_commands: Vec<crate::autocomplete::SlashCommandEntry>,
}

pub(crate) fn attach_capabilities() -> Vec<pa_types::daemon::DaemonClientCapability> {
    vec![
        "attach_snapshot".to_string(),
        "event_sequence".to_string(),
        "slim_attach".to_string(),
        "elide_snapshot_images".to_string(),
        "windowed_snapshot".to_string(),
        pa_types::daemon::message_delta::MESSAGE_UPDATE_DELTA_CAPABILITY.to_string(),
        pa_types::question::QUESTIONS_CAPABILITY.to_string(),
    ]
}

pub(crate) fn last_assistant_text_of(chat: &[ChatEntry]) -> Option<String> {
    chat.iter().rev().find_map(|entry| match entry {
        ChatEntry::Assistant(message) => {
            message.blocks.iter().rev().find_map(|block| match block {
                MessageBlock::Text(text) => Some(text.clone()),
                MessageBlock::Thinking(_) => None,
            })
        }
        _ => None,
    })
}

/// The run summary row a failed attempt left: its chat index (the row is popped only while it is
/// still the last entry) and the run's start.
#[derive(Clone, Copy)]
struct AttemptSummary {
    index: usize,
    since: std::time::Instant,
}

pub(crate) struct SessionUi {
    pub(crate) client: DaemonClient,
    pub(crate) active_session_id: String,
    pub(crate) session_id: String,
    /// The worker generation of this run's attach; the layout handoff pairs it with
    /// the attach's event sequence so a restarted worker never serves a stale handoff.
    pub(crate) attach_event_generation: String,
    /// The event sequence of this run's attach: the handoff's ADOPT keys on the next attach's value
    /// — a match means the re-entry rebuilt the handoff's exact entries.
    pub(crate) attach_event_sequence: u64,
    /// The LATEST event sequence — the attach's value, then the max over every event's
    /// `meta.sequence` — the handoff's STASH key, so a turn during the run advances it past the
    /// run's attach sequence.
    pub(crate) last_event_sequence: u64,
    /// Whether the attach supplied the resume cursor: a cursor-less attach stashes
    /// nothing — its collapsed empty/zero key could alias across attaches of the same entry count.
    pub(crate) attach_cursor_present: bool,
    session_name: Option<String>,
    cwd: PathBuf,
    session_dir: Option<PathBuf>,
    script_path: Option<PathBuf>,
    model_selection: ModelSelection,
    /// The `--models` scope patterns carried into every `create` config: the daemon resolves them
    /// per create, so a `/new` session keeps the scope.
    models: Option<Vec<String>>,
    /// The `/model` picker's catalog: a startup snapshot (the bundled
    /// fallback), replaced by the daemon's `get_model_catalog` response.
    model_catalog: Vec<pa_types::ai::Model>,
    model_configured_providers: std::collections::HashSet<String>,
    /// Each catalog model's billing mode (`provider/id` keys) from the last `get_model_catalog`
    /// response; empty until the first refresh lands.
    model_billing: std::collections::HashMap<String, pa_types::billing::BillingMode>,
    /// The session's account per multi-credential provider, from the daemon's catalog answer.
    model_accounts: std::collections::BTreeMap<String, String>,
    /// Each multi-credential provider's named credentials, from the daemon's catalog answer.
    model_account_choices:
        std::collections::BTreeMap<String, Vec<crate::model_picker::AccountChoice>>,
    /// The settings recent-model list (`provider/id` keys, newest first).
    model_recent_models: Vec<String>,
    /// The composer's recent-model cycle run, while consecutive presses walk the list.
    recent_cycle: Option<recent_models::RecentCycle>,
    /// The recent-model actions already reported this run (one report per action).
    recent_model_reported: Vec<&'static str>,
    /// The settings favorite-model list (`provider/id` keys, in the order they were added), read
    /// once when the UI starts and kept in step with each toggle the picker persists.
    model_favorite_models: Vec<String>,
    default_thinking_level: Option<String>,
    models_fetched_at: Option<std::time::Instant>,
    pasted_images: std::collections::BTreeMap<u64, LoadedImage>,
    next_image_marker_id: u64,
    telemetry_disabled: Option<bool>,
    code_block_indent: String,
    tree_filter_mode: crate::tree_list::FilterMode,
    branch_summary_skip_prompt: bool,
    /// The transcript index of the last `note` status row: consecutive
    /// notes rewrite it in place; any later entry invalidates it.
    last_status_index: Option<usize>,
    show_images: bool,
    fullscreen_mouse: bool,
    speed_display_enabled: bool,
    /// Per-session output tok/sec accumulation over completed responses;
    /// `None` until the first sample, a rebind restarts it.
    speed_stats: Option<SpeedStats>,
    service_tier: Option<String>,
    pending_model_fallback_message: Option<String>,
    client_settings: Option<std::sync::Arc<dyn crate::client_settings::ClientSettings>>,
    /// The ban-risk warning's view-local dedup (TS
    /// `anthropicSubscriptionWarningShown`): this VIEW's own
    /// once-per-instance gate. The once-per-SESSION-lifecycle gate (the
    /// operator 2026-09-29 fix for the every-open re-warn) is the
    /// daemon-side marker — see [`AnthropicWarningMarker`],
    /// [`Self::anthropic_warning_already_shown`] and
    /// [`Self::mark_anthropic_warning_shown`].
    anthropic_subscription_warning_shown: bool,
    /// The session's persisted marker as the last attach snapshot reported it
    /// (`summary.anthropicWarningShown`; `false` when the field is absent, so the
    /// gate fails open): the startup check reads it instead of a `get_state`.
    attached_anthropic_warning_shown: bool,
    /// The in-flight `mark_anthropic_warning_shown` fire-and-forget: set
    /// when the mark task is spawned, cleared by the task itself at its
    /// end (ack, error, or bound) — the headless exit gate reads it so a
    /// scripted run never ends with the durable write still in flight.
    anthropic_warning_mark_pending: std::sync::Arc<std::sync::atomic::AtomicBool>,
    /// The side-question run currently streaming (TS `activeSideQuestionId`):
    /// at most one run per client, exactly like the daemon enforces.
    active_side_question_id: Option<String>,
    side_question_counter: u64,
    /// The `/better` run in flight (its side-run id): one at a time, Esc cancels it.
    better_run: Option<String>,
    /// The last `/better` rewrite the composer received, until the user sends something.
    better_inserted: Option<better::InsertedRewrite>,
    /// A `/share` gist upload in flight: aborting kills `gh` (kill-on-drop).
    share: Option<ShareRun>,
    share_notes: mpsc::UnboundedSender<ShareNote>,
    reload: Option<tokio::task::JoinHandle<()>>,
    reload_notes: mpsc::UnboundedSender<ReloadNote>,
    trace_upload: Option<TraceUploadAllRun>,
    traces_upload_notes: mpsc::UnboundedSender<crate::traces::TraceUploadAllNote>,
    pending_traces_login: Option<TracesLoginIntent>,
    /// The in-flight traces login's enable intent: taken from the park
    /// when the flow spawns, consumed by the settle.
    traces_login_run: Option<TracesLoginIntent>,
    /// The generation of the in-flight traces login: a late settle from a
    /// superseded run never clears the newer login's panel.
    traces_login_gen: u64,
    catalog_updates: mpsc::UnboundedSender<ModelCatalogUpdate>,
    heartbeat_updates: mpsc::UnboundedSender<HeartbeatsUpdate>,
    pending_snapshot: Option<Vec<ChatEntry>>,
    /// One-shot: free the heap of the first frame rendered after an attach fold — the
    /// frame's visible-window materialization is its own, bigger transient.
    trim_after_frame: bool,
    pending_model: Option<String>,
    pending_model_provider: Option<String>,
    pending_thinking_suffix: Option<String>,
    pending_queue: Option<crate::queued::QueuedMessages>,
    /// The attach snapshot's todo list and open question, mounted with the rebuilt view.
    pending_interaction: Option<(
        pa_types::todo::TodoList,
        Option<pa_types::question::Question>,
    )>,
    queue_selection: crate::queued::QueueSelection,
    context: Option<crate::chrome::ContextUsage>,
    /// The session's auto-compaction switch: on, the tray gauge ticks the threshold.
    auto_compaction: bool,
    list_rows: Vec<Value>,
    pub(crate) turn_active: bool,
    /// Completed turns observed on this connection. A prompt ACK may arrive
    /// after its entire streamed turn; it must not restart the loader then.
    turn_ends_seen: u64,
    last_prompt_turn_end: u64,
    /// Live user rows observed on this connection: a prompt lands as exactly one, whether it
    /// runs its own turn or a running turn reads it as a steer.
    user_rows_seen: u64,
    last_prompt_user_row: u64,
    /// The session's queue delivery mode: `all` delivers the queued steering prefix as one batched
    /// turn at the boundary; `one-at-a-time` one per turn (product default `all`).
    pub(crate) steering_mode: String,
    streaming_index: Option<usize>,
    working_tokens: LoaderTokenTracker,
    /// The turn already surfaced its error (a failed assistant message or
    /// a retry-exhausted banner); the `turn_end` error stays silent then.
    turn_error_shown: bool,
    /// The running retry episode's backoff so far: the sum of its `auto_retry_start` delays (the
    /// receipt's wait). Only the waits count, never an attempt's own streaming time. It outlives
    /// the attempts' own runs (each failed attempt's `agent_end` precedes its retry), and resets
    /// at a turn start with no countdown up and at a transcript replace, so an episode that never
    /// saw its end (an abort, a session switch) cannot leak into a later receipt.
    retry_episode_waited: Option<std::time::Duration>,
    /// A recovered episode's measured wait, held for its `provider_retry_outcome` row.
    retry_waited: Option<std::time::Duration>,
    /// The executing tool calls' live-line titles, in start order: when one of several parallel
    /// calls ends, the loader keeps the newest remaining title instead of falling back to waiting.
    running_tool_labels: Vec<(String, String)>,
    /// The run summary a failed attempt's `agent_end` pushed under its error row: the retry that
    /// supersedes the attempt pops both.
    attempt_summary: Option<AttemptSummary>,
    /// The retry episode's first run start: the retried run's loader and summary keep it, so the
    /// one summary left covers the whole episode.
    retry_run_since: Option<std::time::Instant>,
    /// The empty composer's self-retiring key hint (its use count persists in the client
    /// settings store).
    pub(crate) composer_hint: notes::RetiringHint,
    /// Serializes the hint count's background saves: each save re-reads the store and writes
    /// only a higher count, so presses landing out of order (or another instance's save) never
    /// lower the persisted value.
    composer_hint_saves: std::sync::Arc<std::sync::Mutex<()>>,
    /// The run's interrupt landed on a running tool (a final result with `details.status:
    /// "aborted"`): the agent ends without an aborted assistant message, so `agent_end` writes the
    /// interrupt row itself.
    tool_aborted: bool,
    /// Tool cards awaiting their final result: registered at their `message_update` or
    /// `tool_execution_start` frame, unregistered by the final result; a failed final frame settles
    /// every pending card.
    pending_tools: std::collections::HashSet<String>,
    /// Tool calls settled by a failed final frame, card or not: late tool
    /// frames land on nothing (a new assistant message re-arms a reused id).
    aborted_tools: std::collections::HashSet<String>,
    pub(crate) last_assistant_text: Option<String>,
    pub(crate) osc_sink: crate::clipboard::OscSink,
    pending_confirm: Option<PendingConfirm>,
    traces: Option<crate::traces::TracesCommandsHandle>,
    provider_auth: Option<crate::provider_auth::ProviderAuthCommandsHandle>,
    /// A model selection parked on the provider's sign-in: the picker applied a model whose
    /// provider is not signed in, and a successful login retries the switch automatically.
    pending_model_sign_in: Option<PendingModelSignIn>,
    auth_panel_notes: mpsc::UnboundedSender<crate::auth_panel::AuthPanelRequest>,
    /// The running panel login's cooperative cancel signal: armed only by flows that
    /// check it between poll steps; a cancelled flow never writes its credential.
    auth_panel_cancel: Option<std::sync::Arc<std::sync::atomic::AtomicBool>>,
    update_commands: Option<crate::update_command::UpdateCommandsHandle>,
    update_notes: mpsc::UnboundedSender<UpdateNote>,
    update_in_flight: bool,
    pub(crate) exit_requested: bool,
    pub(crate) open_agents_view: bool,
    pub(crate) scoped_agents_view: Option<crate::agents_view::AgentsViewScope>,
    /// The folder a resume entry (bare `/resume`, `app.session.resume`) opens the agents view
    /// scoped to: this session's cwd. `None` for every other entry (the global view).
    pub(crate) resume_folder: Option<PathBuf>,
    roster: Vec<Value>,
    heartbeat_catalog: Vec<HeartbeatEntry>,
    heartbeat_refresh_in_flight: bool,
    heartbeat_refresh_queued: bool,
    heartbeat_refresh_epoch: u64,
    command_updates: mpsc::UnboundedSender<CommandCatalogUpdate>,
    command_refresh_epoch: u64,
    skill_commands_cache: Vec<crate::autocomplete::SlashCommandEntry>,
    bash_activities: Value,
    /// Monotonic id of the latest issued kernel-bash list request; a late response from an older
    /// request must not repaint a newer snapshot.
    bash_list_epoch: u64,
    bash_updates: mpsc::UnboundedSender<BashActivityUpdate>,
    /// The turn-end stats refresh's reply channel (see `spawn_stats_refresh`).
    stats_updates: mpsc::UnboundedSender<StatsUpdate>,
    /// The newest issued stats refresh; an older reply is dropped on arrival.
    stats_generation: u64,
    /// The `/usage` page's reply channel (see `spawn_usage_fetches`).
    usage_updates: mpsc::UnboundedSender<UsageUpdate>,
    /// The newest issued `/usage` fetch; the open page drops an older generation's halves.
    usage_generation: u64,
    /// The last fetched `/usage` halves: a reopened page shows them while it refreshes.
    usage_quotas: Option<pa_types::provider_usage::QuotaReport>,
    usage_spend: Option<pa_types::provider_usage::SpendHistory>,
    /// The context window's reply channel (see `spawn_context_fetch`).
    context_updates: mpsc::UnboundedSender<ContextUpdate>,
    /// The newest issued breakdown request; the open window drops an older reply.
    context_generation: u64,
    /// The last landed breakdown: a reopened window shows it while it refreshes.
    context_breakdown: Option<pa_types::context_breakdown::ContextBreakdown>,
    /// The tray reset chip's source: the session's last rate-limited response.
    rate_limit_reset: Option<usage::RateLimitReset>,
    /// Reset chips shown since the last `/usage` close (its adoption event carries the count).
    reset_chips_shown: u64,
    /// When the title's plan quota window resets (its countdown's repaint deadline).
    plan_quota_resets_at_ms: Option<i64>,
    /// The last `factory_activity` graph reply (the dock count's cache and
    /// the page open's mount, the `bash_activities` pattern): the
    /// always-on 2s poll keeps it current whether or not the page is
    /// open.
    factory_graph: serde_json::Value,
    /// The durable session id the open `/factory` view was mounted on: the
    /// rebind fold keeps the view across a same-session reattach (`Unknown
    /// active session` recovery) and closes it only when a different
    /// session actually takes the view's place.
    factory_view_session: Option<String>,
    /// Whether one factory refresh is still in flight (the heartbeat
    /// refresh's serialization: the tick is only a cadence floor, so it
    /// queues behind the in-flight cycle instead of minting a newer epoch
    /// the in-flight reply could never match).
    factory_refresh_in_flight: bool,
    /// A tick that fired while a refresh was in flight: the fold launches
    /// this trailing refresh once the in-flight cycle delivers.
    factory_refresh_queued: bool,
    /// Monotonic id of the latest issued factory refresh; an older
    /// response never repaints a newer snapshot.
    factory_list_epoch: u64,
    /// Where background factory refreshes deliver the run graph (the run
    /// loop folds them into the open view).
    factory_updates: mpsc::UnboundedSender<FactoryUpdate>,
    /// Where the spawned `cycle_thinking_level` round trips deliver (the run loop folds the
    /// level into the tray and the composer edge).
    thinking_cycle_notes: mpsc::UnboundedSender<ThinkingCycleNote>,
    /// The open view's selected run id: the refresh's watch target.
    factory_selected_run: Option<String>,
    /// The activity dock holds keyboard focus (and renders expanded).
    subagents_focused: bool,
    activity_group: crate::chrome::ActivityGroup,
    subagent_counts: crate::subagents::SubagentCounts,
    /// This session's persisted file path (family identity of the
    /// subagent linkage; `None` for unpersisted sessions).
    session_file: Option<String>,
    pub(crate) pending_selection: Option<SessionSelection>,
    pub(crate) pending_selection_rlm_depth: Option<u32>,
    pub(crate) pending_selection_origin: Option<crate::interactive::SelectionOrigin>,
    /// Whether this run may hand the terminal back to the agents view:
    /// false only for `--no-session` runs.
    pub(crate) return_to_agents_view: bool,
    /// The open panel was mounted by an agents-view activity line: its close hands the pane back
    /// to the agents view instead of the dock.
    panel_returns_to_agents_view: bool,
    client_auth: Option<crate::client_auth::ClientAuthCommandsHandle>,
    keybindings: crate::keybindings::KeybindingsManager,
    prompt_stash: std::sync::Arc<std::sync::Mutex<crate::prompt_stash::PromptStashStore>>,
    stash_session_id: String,
    pub(crate) dirty: bool,
    /// The Ctrl+C exit hint: a second press inside the window terminates
    /// the client, regardless of turn state.
    ctrl_c_hint_until: Option<Instant>,
    /// The draft the last Ctrl+C cleared, until Up recalls it (the recall is counted once).
    cleared_draft: Option<String>,
    pub(crate) goal_view: GoalView,
    notes: mpsc::UnboundedSender<String>,
    compaction_abort_notes: mpsc::UnboundedSender<CompactionAbortNote>,
    /// The ordered inbox the single submit worker drains: one in-flight request at a time keeps the
    /// wire in submit order while the key path stays free of the round trip; the worker owns its
    /// outcome sender.
    prompt_orders: mpsc::UnboundedSender<PromptOrder>,
    /// Monotonic submit generation: every submit bumps it, and a failed
    /// one's draft-restore right dies under any newer submit.
    input_submission_generation: u64,
    /// Armed prompt round trips (one per spawned request): the headless
    /// idle and exit gates treat an in-flight submit as busy.
    prompt_in_flight: usize,
    /// A compaction settled: the tray's context usage refreshes.
    pub(crate) compaction_settled: bool,
    pub(crate) window: window::TranscriptWindow,
    page_notes: mpsc::UnboundedSender<window::TranscriptPageNote>,
    /// Adoption telemetry (counted into `tui exit`); `None` drops events.
    pub(crate) telemetry: Option<std::sync::Arc<dyn crate::interactive::InteractionTelemetry>>,
    scroll_adoption_emitted: bool,
    /// The transcript navigation actions already reported this run (one report per action).
    navigation_reported: Vec<&'static str>,
    /// The transcript search outcomes already reported this run (one report per outcome).
    search_reported: Vec<crate::view::search::SearchOutcome>,
    /// The shortcut overview's open was reported this run (one report per run).
    shortcuts_reported: bool,
    /// The left-press gesture counter: a second and third press on one cell select a word and
    /// a row.
    clicks: crate::selection_gesture::ClickTracker,
    /// What the current press selects; its copy reports this kind.
    selection_kind: crate::selection_gesture::SelectionKind,
    /// The selection kinds whose copy was already reported this run (one report per kind).
    selection_kinds_reported: Vec<crate::selection_gesture::SelectionKind>,
    /// The wheel's acceleration across a fast spin.
    wheel: crate::mouse::WheelAcceleration,
    /// The session changes panel actions already reported this run (one report per action).
    changes_reported: Vec<&'static str>,
    /// What the terminal last reported about its focus; focused until it reports otherwise, so
    /// a terminal that never reports is never signalled.
    pub(crate) terminal_focused: bool,
    /// The reasons an unfocused signal was already reported for this run.
    unfocused_signal_reported: Vec<&'static str>,
    /// The attention signals a headless run captured in place of a terminal write.
    pub(crate) attention_signals: Vec<String>,
    pub(crate) exit_reason: &'static str,
    /// The daemon connection's recovery state, written only through its transition
    /// ([`crate::interactive::reconnect::Connection::on`]).
    pub(crate) connection: crate::interactive::reconnect::Connection,
    pub(crate) pending_rebind: Option<String>,
    pub(crate) exit_guard: crate::exit_guard::ExitGuard,
    /// The armed double-Escape action: "tree" or "clear", taken by the
    /// second press inside the 500ms window.
    escape_repeat_action: Option<&'static str>,
    escape_repeat_until: Option<Instant>,
    /// Whether the double-Escape tree shortcut already fired for this input chain (operator ruling
    /// 2026-09-29: the repeat-opened tree's dismissal must not re-enter the open cycle).
    escape_tree_shortcut_spent: bool,
    /// The `!`/`!!` user-bash lane's client-side running flag (optimistic on
    /// submit, patched by `bash_start`/`bash_end`).
    user_bash_running: bool,
    user_bash_card: Option<String>,
    user_bash_started_at: Option<std::time::Instant>,
    user_bash_counter: u64,
    /// The attached snapshot's bash slot state, consumed by the next
    /// transcript rebuild: a same-session resync runs the `bashFinished` edge off it.
    resync_bash: Option<ResyncBash>,
    /// The LAST HUMAN PROMPT's wall-clock time (unix ms) from the attach snapshot's newest user
    /// message: the rebuilt loader anchors its elapsed clock here (operator ruling 2026-09-28: the
    /// waiting/executing timer never resets on a view transition).
    loader_anchor_ms: Option<u64>,
    /// The open run's clock was started by its submit's ack, before its `agent_start` arrived:
    /// that `agent_start` belongs to the run already timed and must not restart its clock.
    /// Cleared by every other loader start and by the run's end.
    run_opened_by_ack: bool,
    /// An in-flight side-conversation bash run: its pane-mounted identity plus
    /// whether it seeds follow-up side questions (the `!` variant, not `!!`).
    side_bash: Option<SideBashRun>,
    /// A discarded side-bash run whose `bash_*` events are swallowed until
    /// its own `bash_end`.
    side_bash_discarded: Option<String>,
    side_bash_counter: u64,
    /// `app.suspend` (default ctrl+z) requested the process-group suspend: the interactive
    /// loop performs the cycle right after dispatch, because the renderer is the loop's terminal.
    suspend_requested: bool,
    external_editor_request: Option<String>,
    /// The `/mcp` view's internal auth resolution: the loop mounts the panel
    /// and spawns the command through the auth seam, never the typed-command path.
    pending_mcp_auth: Option<McpAuthIntent>,
    /// The editor holds the user's own text (the Tab path's restored browse draft, or the text
    /// ctrl+l opened the picker over), not a typed command partial: a picker apply must keep it.
    picker_restored_draft: bool,
    suspend_adoption_emitted: bool,
    selection_auto_scroll: Option<SelectionAutoScroll>,
    selection_adoption_emitted: bool,
    /// Texts copied out by finished selections this run (headless runs
    /// have no terminal to write OSC 52 to; the verifier reads these).
    pub(crate) copies: Vec<String>,
    pub(crate) pressed_hyperlink: Option<String>,
    pub(crate) left_mouse_dragged: bool,
    /// Links opened by clicks this run (headless runs have no terminal to
    /// hand a browser to; the verifier reads these).
    pub(crate) opened_urls: Vec<String>,
    /// The click target under the last plain left press: the release fires it
    /// when it lands on the same row without a drag between.
    pub(crate) pressed_click: Option<PressedClick>,
    click_adoption_emitted: bool,
    /// Full-screen image viewer opens this run (`tui inline images rendered`).
    pub(crate) image_viewer_opens: u64,
    /// A picker a tray click asked for: the click dispatch is synchronous, so the interactive
    /// loop opens it right after the mouse report ([`SessionUi::open_toolbar_picker`]).
    pub(crate) toolbar_picker: Option<ToolbarPicker>,
    /// The tray pickers' adoption counts this run (`tui toolbar pickers used`).
    pub(crate) toolbar_picker_counts: crate::interactive::ToolbarPickerCounts,
    /// The run's todo-tray and question-panel adoption counts (`tui todos and questions`).
    pub(crate) todo_question_counts: crate::interactive::TodoQuestionCounts,
    /// The run's block toggles by kind (`tui blocks toggled` at exit).
    pub(crate) block_toggles: crate::interactive::BlockToggleCounts,
    /// The run's rewinds by choice and their files (`tui rewinds used` at exit).
    pub(crate) rewind_counts: crate::interactive::RewindCounts,
}

/// The reattach outcome for `reattach_after_recovery`: the budget expiry (a queued attach waiting
/// out a slow restore, §10.4) is a RETRY outcome; only a true attach error is an `Err`.
/// The picker a click on the tray's model id or thinking level asked for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ToolbarPicker {
    /// The model id: the `/model` picker.
    Model,
    /// The thinking level: the `/effort` picker.
    Effort,
}

pub(crate) enum ReattachOutcome {
    Attached,
    AttachBudgetExceeded,
}

pub(crate) enum RebuildKind {
    /// A new session took the view's place (`/new`, `/switch`, startup):
    /// the previous session's held cards die with its transcript.
    Rebind,
    /// The same session re-attached after an update restart (§10): the held cards stay
    /// mounted and the `bashFinished` edge settles a run that ended behind the dead link.
    Resync,
}

/// Where a compact-dock focus hand-off comes from (TS
/// `focusSubagentSummary`, shared by `app.subagents.focus` and the
/// editor's move-below-prompt hook): the landing group differs per
/// caller.
enum DockFocusSource {
    /// The editor's Down at the prompt's end (TS `onMoveBelowPrompt`
    /// -> `focusSubagentSummary`): lands on the subagents group.
    PromptDown,
    Shortcut,
}

/// How the attach settles the dock's data before the rebuild renders.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum DockFold {
    /// Clear and fold the first `heartbeats_list` and `list_kernel_bash` responses into the session
    /// before the attach returns: the dock's counts are first-frame state — the first content frame
    /// reads the final counts.
    FirstFrame,
    /// Clear and hand the dock to the background refreshes: a brand-new session owns nothing, so
    /// its dock is deterministically empty — waiting on two registry reads would only delay the
    /// first frame.
    Fresh,
    /// Hold the dock's data and let the background refreshes update it: a same-session re-attach of
    /// an already-up surface (§10.4 recovery, session reconnect) must not flicker its dock away.
    Held,
}

impl SessionUi {
    /// Take the one-shot post-first-frame trim request.
    pub(crate) fn take_trim_after_frame(&mut self) -> bool {
        std::mem::take(&mut self.trim_after_frame)
    }

    /// Hand the keyboard focus to the dock on its selected group (operator ruling
    /// 2026-09-26: leaving a panel lands on the panel's own dock item, never the prompt bar).
    fn focus_activity_dock(&mut self, view: &mut AgentView) {
        self.subagents_focused = true;
        self.update_subagent_summary(view);
    }

    /// Materialize parked editor autocomplete requests once the input queue drains (the editor
    /// defers dropdown materialization past the keystroke batch).
    pub(crate) fn materialize_editor_autocomplete(&mut self, view: &mut AgentView) {
        let was_showing = view.editor.is_showing_autocomplete();
        let was_pending = view.editor.has_pending_autocomplete();
        view.editor.materialize_autocomplete();
        for event in view.editor.take_events() {
            if let crate::editor::EditorEvent::Changed(text) = event {
                if !text.is_empty() {
                    self.clear_ctrl_c_hint();
                }
                self.dirty = true;
            }
        }
        if view.editor.is_showing_autocomplete() != was_showing {
            self.dirty = true;
        }
        // A background `@` search resolving repaints even when the menu was already open:
        // its rows are replaced in place, so the showing-state check above cannot see it.
        if was_pending && !view.editor.has_pending_autocomplete() {
            self.dirty = true;
        }
    }

    fn session_display(&self) -> String {
        self.session_name
            .clone()
            .unwrap_or_else(|| crate::chrome::display_name(&self.cwd.to_string_lossy()))
    }

    async fn bounded_request(&self, timeout: Duration, command: DaemonCommand) -> Result<Value> {
        tokio::time::timeout(timeout, self.client.request_ok(command))
            .await
            .map_err(|_| {
                anyhow!(
                    "timed out after {}ms waiting for the Prime Agent daemon response",
                    timeout.as_millis()
                )
            })?
    }

    /// Recompute the model-eligibility autocomplete state (`/fast` hidden when the model is not
    /// fast-mode-eligible, the `/tier` and `/effort` argument choices): call after every point the
    /// model id, tier, or thinking level can move.
    fn update_model_eligibility_filters(&self, view: &mut AgentView) {
        let eligible = self
            .current_model_entry(view)
            .is_some_and(pa_types::ai::supports_fast_mode);
        let mut hidden = std::collections::HashSet::new();
        if !eligible {
            hidden.insert("fast".to_string());
        }
        view.editor.set_autocomplete_hidden_commands(hidden);
        view.editor
            .set_autocomplete_argument_completions("tier", self.tier_completion_items(view));
        view.editor
            .set_autocomplete_argument_completions("effort", self.effort_completion_items(view));
    }

    /// The `/effort` choices: the levels the current model supports (catalog-local, no daemon
    /// read), the active one marked `(current)`. An unknown model offers none.
    fn effort_completion_items(&self, view: &AgentView) -> crate::autocomplete::ArgumentChoices {
        let Some(model) = self.current_model_entry(view) else {
            return crate::autocomplete::ArgumentChoices::default();
        };
        let current = view.chrome.thinking_suffix.as_deref().unwrap_or("off");
        let items = pa_types::ai::get_supported_thinking_levels(model)
            .into_iter()
            .map(|level| {
                let level = level.wire_name();
                let description = crate::effort_picker::level_description(level);
                let description = if level == current {
                    format!("{description} (current)")
                } else {
                    description.to_string()
                };
                crate::autocomplete::CompletionItem {
                    value: level.to_string(),
                    label: level.to_string(),
                    description: Some(description),
                    argument_hint: None,
                    source_tag: None,
                }
            })
            .collect();
        crate::autocomplete::ArgumentChoices {
            items,
            current: Some(current.to_string()),
        }
    }

    /// The `/tier` choices (`scale` is not a user-facing choice): `default` plus
    /// the tiers the current model supports, in the TS order.
    fn available_service_tiers(&self, view: &AgentView) -> Vec<&'static str> {
        let Some(model) = self.current_model_entry(view) else {
            return vec!["default"];
        };
        let mut tiers = vec!["default"];
        for tier in [
            pa_types::ai::ServiceTier::Flex,
            pa_types::ai::ServiceTier::Priority,
            pa_types::ai::ServiceTier::Auto,
        ] {
            if pa_types::ai::supports_service_tier(model, tier) {
                tiers.push(match tier {
                    pa_types::ai::ServiceTier::Flex => "flex",
                    pa_types::ai::ServiceTier::Priority => "priority",
                    pa_types::ai::ServiceTier::Auto => "auto",
                    _ => unreachable!("the loop names every choice"),
                });
            }
        }
        tiers
    }

    fn tier_completion_items(&self, view: &AgentView) -> crate::autocomplete::ArgumentChoices {
        let current = self.service_tier.as_deref().unwrap_or("default");
        let items = self
            .available_service_tiers(view)
            .into_iter()
            .map(|tier| {
                // The one descriptions owner: the settings row's submenu
                // exports the TS `SERVICE_TIER_OPTIONS` table.
                let description = crate::settings_menu::service_tier_description(tier);
                let description = if tier == current {
                    format!("{description} (current)")
                } else {
                    description.to_string()
                };
                crate::autocomplete::CompletionItem {
                    value: tier.to_string(),
                    label: tier.to_string(),
                    description: Some(description),
                    argument_hint: None,
                    source_tag: None,
                }
            })
            .collect();
        crate::autocomplete::ArgumentChoices {
            items,
            current: Some(current.to_string()),
        }
    }

    /// `/tier [tier]`: without an argument report the current tier and the available ones; an
    /// unsupported tier errors with the available list; a supported one applies through the same
    /// daemon switch as `/fast`.
    async fn handle_tier_command(&mut self, view: &mut AgentView, args: &str) {
        let tiers = self.available_service_tiers(view);
        let requested = args.trim().to_lowercase();
        if requested.is_empty() {
            let current = self.service_tier.as_deref().unwrap_or("default");
            self.note(
                &format!("Service tier: {current} (available: {})", tiers.join(", ")),
                view,
            );
            return;
        }
        if !tiers.contains(&requested.as_str()) {
            self.error_row(
                &format!(
                    "Service tier '{requested}' is not available for the current model. Available: {}",
                    tiers.join(", ")
                ),
                view,
            );
            return;
        }
        let Ok(tier) =
            serde_json::from_value::<pa_types::ai::ServiceTier>(Value::String(requested.clone()))
        else {
            self.error_row(&format!("Unknown service tier: {requested}"), view);
            return;
        };
        let switched = self
            .bounded_request(
                Duration::from_millis(UI_REQUEST_TIMEOUT_MS),
                DaemonCommand::SetServiceTier {
                    id: None,
                    active_session_id: self.active_session_id.clone(),
                    service_tier: Some(tier),
                    rest: Map::default(),
                },
            )
            .await;
        if let Err(error) = switched {
            self.error_row(&format!("{error:#}"), view);
            return;
        }
        // The status row reports what the session actually applied; a state read that fails or
        // omits the tier shows no success row — the stale local tier must not report an apply that
        // did not confirm.
        let Some(state) = self.connection_state(view).await else {
            return;
        };
        let Some(applied) = state
            .get("serviceTier")
            .and_then(Value::as_str)
            .map(str::to_string)
        else {
            return;
        };
        self.service_tier = Some(applied.clone());
        view.chrome.service_tier = Some(applied.clone());
        self.update_model_eligibility_filters(view);
        self.note(&format!("Service tier: {applied}"), view);
    }

    /// The images whose markers are present in `text`, or `None` when there are none: attachments
    /// always reach the session — a text-only session model is routed to `settings.imageModel` at
    /// dispatch or the turn fails there, so nothing is silently downgraded.
    fn collect_images_for(&self, text: &str, _view: &AgentView) -> Option<serde_json::Value> {
        let images: Vec<&LoadedImage> = collect_marked_images(&self.pasted_images, text)
            .into_iter()
            .map(|(_, image)| image)
            .collect();
        if images.is_empty() {
            return None;
        }
        Some(serde_json::Value::Array(
            images
                .iter()
                .map(|image| {
                    serde_json::json!({
                        "type": "image",
                        "data": image.data,
                        "mimeType": image.mime_type,
                    })
                })
                .collect(),
        ))
    }

    pub(crate) fn prompt_submits_in_flight(&self) -> usize {
        self.prompt_in_flight
    }
}

impl SessionUi {
    pub(crate) fn reload_pending(&self) -> bool {
        self.reload.is_some()
    }

    /// The settled external-editor round trip: a saved text replaces the editor draft; a non-zero
    /// exit keeps it (TS is silent); an IO/spawn failure surfaces the error row TS swallows.
    pub(crate) fn apply_external_editor_outcome(
        &mut self,
        outcome: anyhow::Result<Option<String>>,
        view: &mut AgentView,
    ) {
        let settled = match outcome {
            Ok(Some(text)) => {
                view.editor.set_text(&text);
                // The saved draft no longer carries the markers the registry describes; clear it
                // the way submit does (TS keeps the stale registry: the same latent bug).
                view.editor
                    .restore_paste_snapshot(crate::editor::EditorPasteSnapshot::default());
                "applied"
            }
            Ok(None) => "unchanged",
            Err(error) => {
                self.error_row(&format!("{error:#}"), view);
                "failed"
            }
        };
        if let Some(telemetry) = self.telemetry.clone() {
            tokio::spawn(async move {
                telemetry.external_editor_used(settled).await;
            });
        }
        self.dirty = true;
    }

    /// Whether the `/mcp` view parked an auth request for the loop to spawn.
    pub(crate) fn pending_mcp_auth(&self) -> bool {
        self.pending_mcp_auth.is_some()
    }

    /// The `tui exit` reason recorded at the point the loop stopped.
    pub(crate) fn exit_reason(&self) -> &'static str {
        self.exit_reason
    }
}

#[cfg(test)]
mod loader_anchor_tests {
    use super::SessionUi;

    /// The anchor clock (Macroscope 2026-09-28: a prompt's age must not be
    /// capped — the retired 24-hour cutoff reset old prompts to a zero loader).
    #[test]
    fn prompts_anchor_at_their_wall_time_and_future_ones_fall_back() {
        let now_ms = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or_default(|since| since.as_millis() as u64);
        let recent = SessionUi::loader_anchor_instant(now_ms - 2_000).expect("recent prompt");
        let rewound = std::time::Instant::now().duration_since(recent).as_millis();
        assert!(
            (1_500..).contains(&rewound),
            "the anchor rewinds to the prompt: {rewound}ms"
        );
        let old = SessionUi::loader_anchor_instant(now_ms - 90_000_000).expect("25-hour prompt");
        let rewound = std::time::Instant::now().duration_since(old).as_millis();
        assert!(
            (89_000_000..).contains(&rewound),
            "a 25h-old prompt keeps its anchor: {rewound}ms"
        );
        assert!(SessionUi::loader_anchor_instant(now_ms + 10_000).is_none());
        // A placeholder-era timestamp anchors at its own wall time (the
        // elapsed reads the wire's garbage, as in TS).
        let placeholder = SessionUi::loader_anchor_instant(1).expect("placeholder anchors");
        let rewound = std::time::Instant::now()
            .duration_since(placeholder)
            .as_millis();
        assert!(
            rewound > u128::from(now_ms - 10_000),
            "the placeholder anchors at its wall time, not the re-attach instant: {rewound}ms"
        );
    }
}
