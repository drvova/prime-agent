//! Interactive agent session over the daemon: attach to a live session, send prompts, render
//! streamed assistant output, and switch sessions. The session loop keeps running in the daemon
//! worker, so closing the UI detaches instead of stopping the session. Two UI sources drive the
//! same loop: a crossterm terminal and a headless plan (the verifier seam: the identical path
//! without a TTY).

use std::collections::VecDeque;
use std::future::Future;
use std::path::PathBuf;
use std::pin::Pin;
use std::time::{Duration, Instant};

use anyhow::Result;
use serde_json::{json, Value};

use crate::daemon_client::DaemonClient;
use crate::daemon_client::DaemonClientEvent;
use crate::daemon_reconnect::RecoveryKind;
use crate::exit_guard::ExitGuard;
use crate::keybindings::KeybindingsManager;
use crate::session_ui::SessionUi;
use crate::view::AgentView;

mod onboarding;

use onboarding::{run_onboarding_phase, PaneDrive};

mod headless;

use headless::HeadlessSettle;

mod render;

pub use headless::{HeadlessPlan, HeadlessStep, UiMode};
pub use onboarding::{ModelReadiness, OnboardingSink, OnboardingTask};
pub(crate) use render::write_flush_rows;
use render::{
    apply_startup_chrome, check_tmux_keyboard_setup, spawn_session_reader, Renderer,
    TerminalHandoff,
};

pub(crate) mod reconnect;

use reconnect::{Connection, ConnectionEffect, ConnectionEvent, ReconnectConnect};
#[cfg(test)]
use reconnect::{ReconnectLoop, DAEMON_SHUTDOWN_RECONNECT_WINDOW, SHUTDOWN_RECONNECT_RETRY};

mod render_pacing;
mod run;

pub use run::{run_interactive, run_interactive_agents_view_open, run_interactive_origin_open};

use crossterm::event::KeyEvent;
use crossterm::terminal;
use ratatui::Terminal;
use tokio::sync::mpsc;

#[cfg(test)]
pub(crate) mod tests;

/// Which session the interactive run opens.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SessionSelection {
    New,
    /// Create a fresh session bound under a parent session (the scoped
    /// agents view's new action): the create records `parent_session_file`
    /// as the session's `parentSessionPath` and runs it at `rlm_depth`
    /// (one below the parent), so every roster surface nests it under the
    /// parent.
    NewChild {
        parent_session_file: PathBuf,
        rlm_depth: u32,
    },
    /// Attach an existing live session by active session id.
    Attach(String),
    Resume(PathBuf),
}

impl SessionSelection {
    /// How a roster summary opens: attach its live runtime
    /// (`activeSessionId`), else resume its saved file (`sessionFile`);
    /// `None` when it has neither.
    pub(crate) fn open_summary(summary: &Value) -> Option<Self> {
        let field = |name: &str| {
            summary
                .get(name)
                .and_then(Value::as_str)
                .filter(|text| !text.is_empty())
        };
        field("activeSessionId")
            .map(|active| Self::Attach(active.to_string()))
            .or_else(|| field("sessionFile").map(|file| Self::Resume(PathBuf::from(file))))
    }
}

/// The session panel an agents-view activity line mounts when its session opens; the panel's close
/// returns to the agents view.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SessionPanel {
    /// The Bash panel, on `shell_id`'s row when a persistent shell row opened it.
    Shells { shell_id: Option<String> },
    /// The factory page, on `row` when a return from a state's session reopened it.
    FactoryRuns {
        row: Option<crate::factory_view::FactoryRow>,
    },
}

/// The page that requested a session (the factory page's state open): leaving the requested
/// session reopens the requesting session with this panel mounted.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SelectionOrigin {
    pub panel: SessionPanel,
    /// The panel's close returns to the agents view (an agents-view activity line mounted it),
    /// not to the chat.
    pub closes_to_agents_view: bool,
}

/// Cap on the exit-path telemetry flush (the `tui exit` event's bound):
/// the analytics sink alone allows up to 1.5s, so an exit-path event is
/// dropped rather than awaited past the exit-within-1s contract. The
/// interactive loop and the composition root's exit paths share this one
/// bound.
pub const TELEMETRY_EXIT_TIMEOUT_MS: u64 = 500;

/// The kernel activity poll cadence: the session's shells/factory refresh and the agents view's
/// activity-line counts and persistent shells list.
pub(crate) const ACTIVITY_POLL_INTERVAL: Duration = Duration::from_secs(2);

/// Explicit model selection carried into every `create` config: the CLI
/// `--provider`/`--model`/`--api-key`/`--thinking` flags, authoritative end-to-end — the
/// daemon worker resolves its session model and thinking level from this selection.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ModelSelection {
    pub provider: Option<String>,
    pub model: Option<String>,
    pub api_key: Option<String>,
    /// `--credential <label|id>`: the stored named credential a new session pins.
    pub credential: Option<String>,
    /// The profile new sessions are created under (`--profile`, switched by `/profile`).
    pub profile: Option<String>,
    /// The requested thinking level (`--thinking`); the worker clamps it to the supported levels.
    pub thinking: Option<pa_types::ai::ModelThinkingLevel>,
}

/// Adoption telemetry for interactive-view interactions: the composition
/// root counts them and reports the counters with `tui exit` (plus `agent
/// command used` per command). pa-tui stays pa-types-only, so the
/// composition root implements this against the telemetry client.
/// The seam is object-safe (held as `Arc<dyn InteractionTelemetry>` in the
/// options and session UI), so the async methods return boxed futures with an
/// explicit `Send` bound instead of RPITIT.
pub trait InteractionTelemetry: Send + Sync {
    /// The first transcript scroll action of a run: `action` is `page_up` / `page_down` / `top` /
    /// `follow`.
    fn scroll_used(
        &self,
        action: &'static str,
        resumed_following: bool,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// A transcript navigation action, the first of each kind in a run (event `tui transcript
    /// navigation`): `action` is `previous_prompt` / `next_prompt` (a prompt jump key) or
    /// `follow_new_output` (the follow key while the pill counted new entries). Never prompt
    /// text. Implementations return at once: the key path spawns it and never waits.
    fn transcript_navigated(
        &self,
        action: &'static str,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// A transcript search closed, the first time per outcome in a run (event `tui transcript
    /// search`): counts and enums only, never the query or a matched row. Implementations return
    /// at once: the key path spawns it and never waits.
    fn transcript_searched(
        &self,
        search: TranscriptSearchReport,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// A recent-model action was used, the first time in a run for each action (event `tui
    /// model recent used`): `action` is `cycle` (the composer's recent-model key switched),
    /// `cycle_none` (the key found no other recent model), or `recent_pick` (the picker applied
    /// a model from its recent group). Never a model or a provider. Implementations return at
    /// once: the key path spawns it and never waits.
    fn model_recent_used(
        &self,
        action: &'static str,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// A session changes panel action, the first of each kind in a run (event `tui session
    /// changes`): `action` is `open` / `scope` / `diff` / `attach`; `files` is how many files the
    /// open scope lists and `untested` how many of them no test or build ran after. Never a path
    /// or a diff. Implementations return at once: the key path spawns it and never waits.
    fn session_changes_used(
        &self,
        action: &'static str,
        files: u64,
        untested: u64,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// The unfocused terminal was signalled that the agent stopped for the user, the first time
    /// per reason in a run (event `tui unfocused signal`): `reason` is `turn_end` / `question`,
    /// `mode` the `terminal.notifyOnTurnEnd` value that chose the signal (`bell` /
    /// `notification`). Implementations return at once: the event path spawns it and never waits.
    fn unfocused_signal_sent(
        &self,
        reason: &'static str,
        mode: &'static str,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// The shortcut overview opened, the first time in a run (event `tui shortcut overlay
    /// opened`). Implementations return at once: the key path spawns it and never waits.
    fn shortcut_overlay_opened(&self) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// The user's keybindings took other actions' default keys, reported once at a run's start
    /// when any did (event `tui keybinding takeovers`): `takeovers` counts the default keys
    /// taken. Never a key or an action name. Implementations return at once: the startup path
    /// spawns it and never waits.
    fn keybinding_takeovers(&self, takeovers: u64)
        -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// A mouse selection was copied, the first time per kind in a run (event `tui mouse
    /// selection`): `kind` is `drag` / `word` (a double click) / `line` (a triple click). Never
    /// the copied text. Implementations return at once: the mouse path spawns it and never
    /// waits.
    fn mouse_selection_copied(
        &self,
        kind: &'static str,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// The run's first selection copy (`tui selection used`): `lines` is the copy's line count.
    fn selection_used(&self, lines: usize) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// The run's first click-driven interaction (`tui click used`): `surface` is `transcript` /
    /// `editor` / `picker`.
    fn click_used(&self, surface: &'static str) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// A builtin command was submitted (`agent command used`): `command`
    /// is the canonical name (`model`, `compact`, ...), client and session
    /// commands alike (TS `captureAgentCommandUsed`).
    fn command_used(&self, command: &'static str) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// A user-visible feature attempt's observed outcome (the
    /// `feature_<name>_<outcome>_count` counters): `feature` is the fixed feature name
    /// (`model`, `effort`, `new`, `resume`, `fork`, `clone`, `tree`,
    /// `login`, `logout`, `goal`, ...), `outcome` the #2117 vocabulary
    /// (`initiated` for an open-picker dispatch, `completed`/`failed`/
    /// `canceled` for direct-action results). The duration is the
    /// observed handling time when the seam measured one.
    fn feature_outcome(
        &self,
        feature: &'static str,
        outcome: &'static str,
        duration_ms: Option<u64>,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// One input lifecycle observation (the `input_<stage>_*` counters): the
    /// submission's id (a fresh uuid per submit) and the observed stage
    /// (`queued` / `dispatch` / `rejected`), with the duration since the
    /// submit was accepted.
    fn input_stage(
        &self,
        input_id: String,
        stage: &'static str,
        outcome: &'static str,
        duration_ms: u64,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// How the client run ended: `reason` is `ctrl_c_twice` / `ctrl_d` / `session_request` /
    /// `daemon_closed`, with whether a turn was still active at exit.
    fn client_exit(
        &self,
        reason: &'static str,
        turn_active: bool,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// The subagent summary line opened the scoped agents view (`tui subagents open`):
    /// `children_total` is the live descendant count at open time.
    fn subagents_view_opened(
        &self,
        children_total: u64,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// The scoped agents view's new action created a session under the
    /// scope root (`tui agents new scoped`): `depth` is the new session's
    /// RLM depth.
    fn scoped_agent_created(&self, depth: u32) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// A crash notice was shown (event `tui crash notice`): `kind` is
    /// `session_crashed` / `session_recovered` / `session_failed` / `daemon_death` /
    /// `session_last_crash`. Never the fault's message or location. Implementations return at
    /// once: the paint path spawns it and never waits.
    fn crash_notice_shown(
        &self,
        kind: &'static str,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// An actionable activity group was opened; never includes command or goal text.
    fn activity_opened(&self, kind: &'static str) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// A menu surface opened (event `tui menu opened`): `menu` names the surface (`model`,
    /// `mcp`, `settings`, or a read-only info panel command), `source` how it opened (`command`,
    /// `tab`, `shortcut`).
    fn menu_opened(
        &self,
        menu: &'static str,
        source: &'static str,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// One image paste attempt (event `tui image paste`; an attached one also counts
    /// `tui_image_paste_count` on `tui exit`): `source` is `clipboard` / `clipboard_file` / `path`,
    /// `outcome` is `attached` / `text` / `no_image` / `too_large` / `unreadable`, `format` the attached
    /// image's sniffed format (`png` / `jpeg` / `gif` / `webp`, `none` when nothing attached).
    /// Implementations return at once: the paste path spawns it and never waits.
    fn image_paste(
        &self,
        source: &'static str,
        outcome: &'static str,
        format: &'static str,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// One login settled with a credential save attempt (event `agent credential added`): `kind`
    /// is `api_key` / `oauth`, `slot` `default` / `named`, `surface` `login` / `model_picker` /
    /// `onboarding`, `outcome` `saved` / `failed` / `cancelled`. Never a provider, a label, or a
    /// credential. Implementations return at once: the login path spawns it and never waits.
    fn credential_added(
        &self,
        kind: &'static str,
        slot: &'static str,
        surface: &'static str,
        outcome: &'static str,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// The run's new session was pinned to a stored named credential (event `agent credential
    /// pinned`): `source` is `flag` (`--credential`). Never a provider, a label, or a credential
    /// id. Implementations return at once: the run spawns it and never waits.
    fn credential_pinned(
        &self,
        source: &'static str,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// The run's profile state at start (event `agent profile state`): `active` reports whether
    /// new sessions are created under a profile; the implementation counts the stored profiles.
    /// Never a profile name. Implementations return at once: the run spawns it and never waits.
    fn profile_state(&self, active: bool) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// A submission parked in the follow-up queue behind a running turn: `lane` is `steering`
    /// (Enter) / `follow_up` (the follow-up key); `steering_mode` is the session's queue delivery
    /// mode (TS `steeringMode`: `all` = batched at the boundary, `one-at-a-time` = one steer per
    /// turn).
    fn queued_input(
        &self,
        lane: &'static str,
        steering_mode: String,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// A parked message was edited through the queue browse (event `tui queue edited`): `action`
    /// is `select` / `edit` (empty text deletes) / `delete` / `reorder`. Never carries the
    /// message text.
    fn queue_edited(&self, action: &'static str) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// The interrupt key fired while messages were parked, dispatching them at once (the pending
    /// strip's `— Esc dispatches now`); counted on `tui exit`. Implementations count and return
    /// at once: the key path never waits on it.
    fn queue_dispatched_now(&self) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// The run's first `app.suspend` cycle (`tui suspend used`): `outcome` is `resumed` (the
    /// SIGCONT continuation restored the terminal) / `failed`.
    fn suspend_used(&self, outcome: &'static str) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// The terminal enhanced-key modes settled (`tui enhanced keys`): `kitty` /
    /// `modify_other_keys` report the established combination.
    fn enhanced_keys(
        &self,
        kitty: bool,
        modify_other_keys: bool,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// The terminal hyperlink (OSC 8) capability resolved for the run (event `tui hyperlinks`):
    /// `enabled` reports whether clickable link rendering is active.
    fn hyperlinks_active(&self, enabled: bool) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// The `!`/`!!` bash shortcut ran a command from the chat view (event `tui bash shortcut
    /// used`): `excluded` is the `!!` variant, and `side_conversation` marks a run inside a
    /// side-question pane.
    fn bash_shortcut_used(
        &self,
        excluded: bool,
        side_conversation: bool,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// A dispatched bang run settled (event `tui bash bang executed`): `duration_bucket` is
    /// `lt_5s` / `5_to_30s` / `30s_plus` / `unknown`, `exit_class` is `zero` / `nonzero` /
    /// `cancelled` / `failed` / `unknown` — primitives only.
    fn bash_bang_executed(
        &self,
        duration_bucket: &'static str,
        exit_class: &'static str,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// A prompt-stash transition (`tui prompt stash`): `action` is `agents_view` /
    /// `session_switch` (a draft stashed on the way out) or `restored`; `had_images` reports
    /// whether the draft carried pasted images.
    fn prompt_stash(
        &self,
        action: &'static str,
        had_images: bool,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// The external editor ran (`tui external editor used`): `outcome` is `applied` (the saved
    /// text replaced the draft), `unchanged` (the editor exited non-zero, the draft kept),
    /// `failed` (an IO/spawn failure), or `no_editor` (neither `$VISUAL` nor `$EDITOR` is set).
    fn external_editor_used(
        &self,
        outcome: &'static str,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// A scoped-models interaction (`tui scoped models used`): `action` is `cycle_forward` /
    /// `cycle_backward` or `toggle_scope`; `scoped` reports whether the cycle ran within the
    /// session's scoped list.
    fn scoped_models_used(
        &self,
        action: &'static str,
        scoped: bool,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// An agents-view action ran (`tui agents action`): `action` is `program_shown` (the ctrl+o
    /// toggle turned a spawn program on) or `renamed` — primitives only.
    fn agents_view_action(
        &self,
        action: &'static str,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// One resume-picker run ended (`tui resume picker closed`): `scope` is the folder scope the
    /// run ended on (`current_folder` / `all_folders`; for an `opened` run, the scope the session
    /// was resumed from), `toggles` the folder toggle's flips during the run, and `outcome`
    /// `opened` or `exited` — primitives only, never a path.
    fn resume_picker_closed(
        &self,
        scope: &'static str,
        toggles: u64,
        outcome: &'static str,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// The run showed inline transcript images (`tui inline images rendered`, emitted at the
    /// run's exit when any image was shown): the distinct images drawn per protocol and the
    /// protocol the terminal resolved to — counts only, never image content or dimensions.
    fn inline_images_rendered(
        &self,
        counts: InlineImageCounts,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// The run used the tray's pickers (`tui toolbar pickers used`, emitted at the run's exit
    /// when it did): counts only. A sink that reports nothing keeps the default.
    fn toolbar_pickers_used(
        &self,
        _counts: ToolbarPickerCounts,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        Box::pin(std::future::ready(()))
    }
    /// The run rewound with the Esc Esc / `/tree` selector (`tui rewinds used`, emitted at the
    /// run's exit when it did): counts by choice and of files restored only. A sink that reports
    /// nothing keeps the default.
    fn rewinds_used(&self, _counts: RewindCounts) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        Box::pin(std::future::ready(()))
    }
    /// The run used the todo tray or the question panel (`tui todos and questions`, emitted at
    /// the run's exit when any count is nonzero) — counts only, never item text, a question, or
    /// an answer.
    fn todos_and_questions(
        &self,
        counts: TodoQuestionCounts,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// The run opened or closed transcript blocks with a click (`tui blocks toggled`, emitted at
    /// the run's exit when any count is nonzero) — counts by block kind only.
    fn blocks_toggled(
        &self,
        counts: BlockToggleCounts,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// One `/usage` page run ended (`tui usage page closed`): how each half landed, the card
    /// count, whether the details view opened, the refreshes, and the tray reset chips shown since
    /// the last close — primitives only, never an
    /// account, an amount, or a URL.
    fn usage_page_closed(
        &self,
        summary: crate::usage_page::UsagePageSummary,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// One context-window run ended (`tui context window closed`): where it opened from, how its
    /// breakdown request landed, and how many category and subagent rows it showed — counts and
    /// enums only, never a label or an amount.
    fn context_view_closed(
        &self,
        summary: crate::context_view::ContextViewSummary,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// One `/model` picker run ended (`tui model picker closed`): whether it switched, the chip
    /// and sort key presses, whether a chip was active, and the closing sort — counts and enums
    /// only, never a model, a provider, or the search text.
    fn model_picker_closed(
        &self,
        summary: crate::model_picker::ModelPickerSummary,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// One live ipython result whose collapsed card renders as bash
    /// (event `tui ipython bash rendered`): the executed `bash()` line share
    /// of the cell and the command count — primitives only, never command
    /// text.
    fn ipython_bash_rendered(
        &self,
        bash_lines: usize,
        cell_lines: usize,
        count: usize,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// A tool call started executing with a live timer; counted on `tui exit`.
    fn live_tool_timer_started(&self) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// The live line gave one piece of turn feedback (see [`TurnFeedback`]); counted on
    /// `tui exit`. Implementations count and return at once: the paint path never waits on it.
    fn turn_feedback_shown(
        &self,
        feedback: TurnFeedback,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// A menu interaction the adoption counters track (see [`MenuUse`]); counted on `tui exit`.
    /// Implementations count and return at once: the key path never waits on it.
    fn menu_used(&self, used: MenuUse) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// A prompt carrying an `@file` mention pill was submitted; counted on `tui exit`.
    /// Implementations count and return at once: the submit path never waits on it.
    fn mention_pill_sent(&self) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    /// Up recalled the draft a Ctrl+C cleared; counted on `tui exit`. Implementations count and
    /// return at once: the key path never waits on it.
    fn draft_recalled(&self) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
}

/// The live-line feedback moments the adoption counters track.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TurnFeedback {
    /// A streaming turn went quiet and the loader said `Waiting on the model` (counted when the
    /// stall ends).
    StallShown,
}

/// The menu interactions the adoption counters track. Never carries a query or a command.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MenuUse {
    /// A slash command was accepted from the completion menu (Tab or Enter on a command row, or
    /// an argument choice).
    SlashCommandAccepted,
    /// An open menu's search query went from empty to non-empty.
    SearchStarted,
}

/// Options for one interactive run. `Debug` skips the telemetry handle (the trait object is not
/// `Debug`).
#[derive(Clone)]
pub struct InteractiveOptions {
    pub socket_path: PathBuf,
    pub cwd: PathBuf,
    /// The model catalog for the `/model` picker (a startup snapshot resolved by the
    /// composition root; the daemon's `get_model_catalog` refresh replaces it once it lands).
    pub model_catalog: Vec<pa_types::ai::Model>,
    /// Providers with configured auth for the picker's sign-in marking.
    pub model_configured_providers: std::collections::HashSet<String>,
    /// The settings recent-model list (`provider/id` keys, newest first).
    pub model_recent_models: Vec<String>,
    /// The settings default thinking level (the picker's effort seed for non-reasoning models).
    pub default_thinking_level: Option<String>,
    /// Persistence directory for new sessions (defaults to the daemon's sessions dir when `None`).
    pub session_dir: Option<PathBuf>,
    /// Scripted faux-engine script path. Verification seam only; the product never sets it.
    pub script_path: Option<PathBuf>,
    /// Model flags to carry into the create config.
    pub model_selection: ModelSelection,
    /// The `--models` scope patterns: raw strings — `provider/id`, globs, `:thinking`
    /// suffixes — that ride the create config's `models` field; the daemon resolves them into
    /// the session's scoped list. `None` leaves the scope unset.
    pub models: Option<Vec<String>>,
    /// Create without a session file (`--no-session`).
    pub no_session: bool,
    pub session: SessionSelection,
    /// Prompt sent immediately after attach (CLI message arguments).
    pub initial_message: Option<String>,
    /// The `terminal.showImages` setting, default true: whether image blocks render their
    /// metadata rows or the `[Image: ...]` placeholders.
    pub show_images: bool,
    /// The `terminal.fullscreenMouse` setting, default true: whether the fullscreen surface
    /// enables SGR mouse tracking and wheel-scrolls the transcript.
    pub fullscreen_mouse: bool,
    pub theme: String,
    /// The chat markdown fenced-code indent (`markdown.codeBlockIndent`, default two spaces).
    pub code_block_indent: String,
    /// The `/tree` selector's initial filter mode (the `treeFilterMode` setting, default view).
    pub tree_filter_mode: String,
    /// The `branchSummary.skipPrompt` setting: `/tree` navigation skips the "Summarize branch?"
    /// question and navigates with no summary.
    pub branch_summary_skip_prompt: bool,
    /// Product version for the brand splash.
    pub version: String,
    /// Run the first-run onboarding flow before the session screen.
    pub onboarding: Option<OnboardingTask>,
    /// Telemetry opt-out: `Some(true)` only when the invocation disabled telemetry; carried on
    /// create/attach so the daemon worker installs no telemetry subscriber.
    pub telemetry_disabled: Option<bool>,
    /// `/mcp login` / `/mcp logout`: the client-side auth flows the composition root provides;
    /// `None` reports the commands as unavailable.
    pub client_auth: Option<crate::client_auth::ClientAuthCommandsHandle>,
    /// `/traces`: the settings + credential state the composition root owns (the trace upload
    /// subsystem stays unported); `None` reports the command as unavailable.
    pub traces: Option<crate::traces::TracesCommandsHandle>,
    /// `/login` + `/logout`: the provider auth flows the composition root owns (credential
    /// storage, OAuth, the provider catalog); `None` reports the commands as unavailable.
    pub provider_auth: Option<crate::provider_auth::ProviderAuthCommandsHandle>,
    /// `/update`: the CLI child runner + the post-update relaunch the composition root owns;
    /// `None` reports the command as unavailable.
    pub update_commands: Option<crate::update_command::UpdateCommandsHandle>,
    /// Adoption telemetry for the interactive view; `None` drops events.
    pub telemetry: Option<std::sync::Arc<dyn InteractionTelemetry>>,
    /// The effective keybindings (defaults merged with the user's `keybindings.json`, loaded by the
    /// composition root): every hint and key handler renders and dispatches through this set.
    pub keybindings: KeybindingsManager,
    /// The client-owned prompt stash store shared across the chat views of this TUI process: a
    /// draft left behind on a session switch returns when the session's chat reopens; the
    /// composition root owns one store per process, so the agents-view loop keeps every stashed
    /// draft.
    pub prompt_stash: std::sync::Arc<std::sync::Mutex<crate::prompt_stash::PromptStashStore>>,
    /// The attached session's persisted RLM depth: the agents view passes it when it opens a
    /// row, and a subagent session renders its `depth N` tray label.
    pub session_rlm_depth: Option<u32>,
    /// Whether the opened session had direct children (TS `sessionHasChildren`).
    pub session_has_children: bool,
    /// The agents view handed the pane back from the dock's scoped panel (`scope_back`): the
    /// reopened chat starts with the dock focused on the panel's own group, instead of the prompt
    /// bar.
    pub restore_dock_focus: bool,
    /// The client-process settings the interactive commands read and persist (`/settings`,
    /// `/fullscreen`); `None` reports the commands' persistence as unavailable.
    pub client_settings: Option<std::sync::Arc<dyn crate::client_settings::ClientSettings>>,
}

#[expect(
    clippy::missing_fields_in_debug,
    reason = "the opaque service handles have no Debug surface; the launch-config rows above are the debug surface"
)]
impl std::fmt::Debug for InteractiveOptions {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("InteractiveOptions")
            .field("socket_path", &self.socket_path)
            .field("cwd", &self.cwd)
            .field("session_dir", &self.session_dir)
            .field("script_path", &self.script_path)
            .field("model_selection", &self.model_selection)
            .field("models", &self.models)
            .field("model_catalog", &self.model_catalog)
            .field("no_session", &self.no_session)
            .field("session", &self.session)
            .field("initial_message", &self.initial_message)
            .field("theme", &self.theme)
            .field("code_block_indent", &self.code_block_indent)
            .field("version", &self.version)
            .field("onboarding", &self.onboarding)
            .field("telemetry_disabled", &self.telemetry_disabled)
            .field("fullscreen_mouse", &self.fullscreen_mouse)
            .field("client_auth", &self.client_auth)
            .field("keybindings", &self.keybindings.get_effective_config())
            .finish()
    }
}

impl InteractiveOptions {
    /// The `create` config carried on every new-session request (the agents view
    /// reuses it as the base of a resume's config).
    #[must_use]
    pub fn create_config(&self) -> Value {
        // `executionMode` is the telemetry execution mode the daemon
        // worker stamps on the session's events (TS main.ts
        // `executionMode: appMode`).
        let mut config = json!({
            "cwd": self.cwd.display().to_string(),
            "executionMode": "interactive",
        });
        if let Some(session_dir) = &self.session_dir {
            config["sessionDir"] = json!(session_dir.display().to_string());
        }
        if let Some(script) = &self.script_path {
            config["script"] = json!(script.display().to_string());
            // A scripted root's spawned children run the same script (the daemon carries
            // `childScript` down the recursion; the print runtime's create sets it too).
            config["childScript"] = json!(script.display().to_string());
        }
        if let Some(provider) = &self.model_selection.provider {
            config["provider"] = json!(provider);
        }
        if let Some(model) = &self.model_selection.model {
            config["model"] = json!(model);
        }
        if let Some(api_key) = &self.model_selection.api_key {
            config["apiKey"] = json!(api_key);
        }
        if let Some(credential) = &self.model_selection.credential {
            config["credential"] = json!(credential);
        }
        if let Some(profile) = &self.model_selection.profile {
            config["profile"] = json!(profile);
        }
        if let Some(thinking) = self.model_selection.thinking {
            config["thinking"] = json!(thinking.wire_name());
        }
        // The raw `--models` patterns ride the create config: the daemon resolves them once per
        // create.
        if let Some(models) = &self.models {
            config["models"] = json!(models);
        }
        // `telemetryDisabled` rides the runtime config: a resume's create reads it back.
        if self.telemetry_disabled == Some(true) {
            config["telemetryDisabled"] = json!(true);
        }
        if let SessionSelection::NewChild {
            parent_session_file,
            rlm_depth,
        } = &self.session
        {
            config["parentSessionPath"] = json!(parent_session_file.to_string_lossy());
            config["rlmDepth"] = json!(rlm_depth);
        }
        config
    }
}

/// Result of an interactive run: session identity plus, in headless mode, the rendered frames.
#[derive(Debug, Clone, Default)]
pub struct InteractiveOutcome {
    pub active_session_id: String,
    pub session_id: String,
    /// The resume-hint line (a resumable, flushed session), for the composition root to print
    /// after the terminal is restored.
    pub resume_hint: Option<String>,
    pub last_assistant_text: Option<String>,
    pub frames: Vec<String>,
    /// OSC 52 clipboard sequences emitted during the run (headless capture only; terminal
    /// runs write them to stdout directly).
    pub clipboard_emissions: Vec<String>,
    /// Terminal attention signals (BEL, OSC 9) the run queued, as the bytes a terminal frame
    /// would have carried (headless capture only; a terminal run writes them with its frames).
    pub attention_signals: Vec<String>,
    /// `/resume` requested the agents view next (return-to-session flow).
    pub return_to_agents_view: bool,
    /// The subagent summary line opened the agents view scoped to this session's subtree;
    /// `None` with `return_to_agents_view` means the plain view.
    pub agents_view_scope: Option<crate::agents_view::AgentsViewScope>,
    /// A resume entry (bare `/resume`, `app.session.resume`) asked for the agents view as the
    /// resume picker over this folder (the session's cwd); `None` with
    /// `return_to_agents_view` keeps the list the session came from.
    pub agents_view_folder: Option<std::path::PathBuf>,
    /// `/resume <selector>` requested this session next.
    pub selection_request: Option<SessionSelection>,
    /// The requested session's RLM depth, when the requester read it from the roster.
    pub selection_rlm_depth: Option<u32>,
    /// Where leaving the requested session returns (see [`SelectionOrigin`]); `None` returns to
    /// the agents view.
    pub selection_origin: Option<SelectionOrigin>,
    /// Texts copied out by finished mouse selections (headless runs have no terminal for
    /// OSC 52; the verifiers read these).
    pub copies: Vec<String>,
    /// Links opened by mouse clicks (headless runs have no terminal to hand a browser to;
    /// the verifiers read these).
    pub opened_urls: Vec<String>,
    /// A startup attach failed on a session that is truly gone: the run hands off to the
    /// agents view and this notice seeds the view's status line.
    pub agents_view_notice: Option<String>,
    /// How many first-draw windows this run served from an adopted cross-view layout handoff
    /// (`view::handoff`): the re-entry's frames are byte-identical either way, so a zero here
    /// is the re-render and a nonzero is the reuse.
    pub handoff_seeds: u32,
}

/// Inputs consumed by the UI loop. Terminal keys arrive one event at a time; headless steps
/// arrive as whole submissions.
/// One run's tray-picker adoption counts (`tui toolbar pickers used`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct ToolbarPickerCounts {
    /// Model pickers a click on the tray's model id opened.
    pub model_picker_opens: u64,
    /// Effort pickers a click on the tray's thinking level opened.
    pub effort_picker_opens: u64,
    /// Thinking levels applied that the model's catalog entry does not list.
    pub unlisted_efforts: u64,
}

impl ToolbarPickerCounts {
    /// Whether the run used any of them.
    #[must_use]
    pub fn any(&self) -> bool {
        self.model_picker_opens + self.effort_picker_opens + self.unlisted_efforts > 0
    }
}

/// One run's rewinds (`tui rewinds used`): each choice taken, the files they restored, and how
/// many found no checkpoint or failed to restore.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct RewindCounts {
    /// "Restore code and conversation" rewinds.
    pub code_and_conversation: u64,
    /// "Restore conversation only" rewinds.
    pub conversation_only: u64,
    /// "Restore code only" rewinds.
    pub code_only: u64,
    /// Files written or removed by the rewinds that restored code.
    pub files_restored: u64,
    /// Code restores that found no checkpoint at or before their point.
    pub no_checkpoint: u64,
    /// Code restores that failed (the workspace cannot be checkpointed, a git error).
    pub failed: u64,
}

impl RewindCounts {
    /// Whether the run rewound at all.
    #[must_use]
    pub fn any(&self) -> bool {
        self.code_and_conversation + self.conversation_only + self.code_only > 0
    }
}

/// One run's inline-image adoption counts (`tui inline images rendered`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InlineImageCounts {
    /// The protocol the terminal resolved to: `kitty`, `iterm2`, `sixel`, or `half_block`.
    pub protocol: &'static str,
    /// Distinct images drawn through each protocol (the half-block count covers terminals
    /// without a pixel protocol).
    pub kitty: u64,
    pub iterm2: u64,
    pub sixel: u64,
    pub half_block: u64,
    /// Full-screen image viewer opens (a click on an inline image).
    pub viewer_opened: u64,
}

/// One closed transcript search (`tui transcript search`), as
/// `InteractionTelemetry::transcript_searched` reports it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TranscriptSearchReport {
    /// How it closed: `jumped` (Enter at a match), `cancelled` (Esc, the view put back), or
    /// `no_match` (closed while the query matched nothing).
    pub outcome: &'static str,
    /// Next and previous match presses.
    pub steps: u64,
    /// Whether a match inside a collapsed card or folded thinking opened it.
    pub revealed: bool,
    /// `complete`, or `loaded_only` when older history lived only in the daemon.
    pub history: &'static str,
}

/// One run's todo-tray and question-panel adoption counts (`tui todos and questions`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct TodoQuestionCounts {
    /// `app.todos.toggle` presses that expanded or collapsed the tray.
    pub todo_tray_toggles: u64,
    /// Questions answered from the panel (any way), and of those, answered with a digit key or
    /// with typed text through `Other…`.
    pub question_answers: u64,
    pub question_digit_answers: u64,
    pub question_other_answers: u64,
    /// Questions declined from the panel (Esc).
    pub question_declines: u64,
    /// Clicks on the panel's rows.
    pub question_clicks: u64,
}

impl TodoQuestionCounts {
    /// Whether the run used either surface at all (the event rides only then).
    #[must_use]
    pub fn any(&self) -> bool {
        *self != Self::default()
    }
}

/// One run's clicks that opened or closed a transcript block (`tui blocks toggled`), by kind.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct BlockToggleCounts {
    /// A tool card's output (the click anywhere on the card).
    pub card: u64,
    /// An assistant thinking block (its header).
    pub thinking: u64,
    /// A cell card's edit diffs (their summary rows).
    pub diff: u64,
    /// A cell card's MCP text results (their headers).
    pub mcp_text: u64,
    /// MCP text results that arrived on cell cards, rendered there as Markdown.
    pub mcp_texts_shown: u64,
}

impl BlockToggleCounts {
    /// Whether the run toggled any block (the event rides only then).
    #[must_use]
    pub fn any(&self) -> bool {
        *self != Self::default()
    }
}

enum UiInput {
    Key(KeyEvent),
    Paste(String),
    /// A decoded mouse report (wheel turns; other reports are consumed at the source).
    Mouse(crate::mouse::MouseEvent),
    /// The terminal reported gaining (`true`) or losing focus.
    Focus(bool),
    Submit(String),
    /// The headless `SubmitAndSettle` step (see [`HeadlessStep`]).
    SubmitAndSettle {
        text: String,
        timeout_ms: u64,
    },
    /// One materialized input-idle tick (the headless `SettleIdle` step).
    SettleIdle,
    /// The end of one terminal write ([`crate::input::ReaderInput::ChunkEnd`]).
    InputChunkEnd,
    WaitIdle {
        timeout_ms: u64,
    },
    WaitRender {
        needle: String,
        timeout_ms: u64,
    },
    WaitGone {
        needle: String,
        timeout_ms: u64,
    },
    ScrollTop,
    Timestamp(std::sync::mpsc::Sender<(Instant, usize)>),
    Resize,
    HeadlessDone,
}
