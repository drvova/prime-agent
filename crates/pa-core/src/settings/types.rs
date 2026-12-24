//! Settings types. All fields optional; JSON values of the wrong type load
//! as `None` (the TS access-time typechecks), never a load error.

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum MermaidRenderingMode {
    Off,
    Final,
    Streaming,
}

/// What an unfocused terminal is sent when a run ends or a question opens.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum TurnEndNotification {
    Off,
    /// The terminal bell (BEL).
    Bell,
    /// A desktop notification through the terminal (OSC 9).
    Notification,
}

/// Thinking levels in wire form ("off" | "minimal" | "low" | "medium" | "high" | "xhigh" | "max").
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ThinkingLevelSetting {
    Off,
    Minimal,
    Low,
    Medium,
    High,
    Xhigh,
    Max,
}

impl ThinkingLevelSetting {
    /// The reverse of [`ThinkingLevelSetting::model_level`]: a live switch (daemon
    /// `set_thinking_level`) persists a model-vocabulary level as the settings default.
    #[must_use]
    pub fn from_model_level(level: pa_types::ai::ModelThinkingLevel) -> ThinkingLevelSetting {
        match level {
            pa_types::ai::ModelThinkingLevel::Off => ThinkingLevelSetting::Off,
            pa_types::ai::ModelThinkingLevel::Minimal => ThinkingLevelSetting::Minimal,
            pa_types::ai::ModelThinkingLevel::Low => ThinkingLevelSetting::Low,
            pa_types::ai::ModelThinkingLevel::Medium => ThinkingLevelSetting::Medium,
            pa_types::ai::ModelThinkingLevel::High => ThinkingLevelSetting::High,
            pa_types::ai::ModelThinkingLevel::Xhigh => ThinkingLevelSetting::Xhigh,
            pa_types::ai::ModelThinkingLevel::Max => ThinkingLevelSetting::Max,
        }
    }

    /// The same level in the shared model vocabulary: the settings default
    /// feeds session thinking-level resolution.
    #[must_use]
    pub fn model_level(self) -> pa_types::ai::ModelThinkingLevel {
        match self {
            ThinkingLevelSetting::Off => pa_types::ai::ModelThinkingLevel::Off,
            ThinkingLevelSetting::Minimal => pa_types::ai::ModelThinkingLevel::Minimal,
            ThinkingLevelSetting::Low => pa_types::ai::ModelThinkingLevel::Low,
            ThinkingLevelSetting::Medium => pa_types::ai::ModelThinkingLevel::Medium,
            ThinkingLevelSetting::High => pa_types::ai::ModelThinkingLevel::High,
            ThinkingLevelSetting::Xhigh => pa_types::ai::ModelThinkingLevel::Xhigh,
            ThinkingLevelSetting::Max => pa_types::ai::ModelThinkingLevel::Max,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum QueueModeSetting {
    All,
    #[serde(alias = "oneAtATime")]
    OneAtATime,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum TransportSetting {
    Auto,
    Sse,
    WebSocket,
    #[serde(rename = "websocket-cached")]
    WebSocketCached,
}

fn deserialize_threshold_percent<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<f64>, D::Error> {
    let value = serde_json::Value::deserialize(deserializer)?;
    Ok(value
        .as_f64()
        .filter(|percent| pa_types::compaction::is_valid_threshold_percent(*percent)))
}

/// `compaction.backgroundPercent`: a valid percentage, or `0` (off); anything else is unset.
fn deserialize_background_percent<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<f64>, D::Error> {
    let value = serde_json::Value::deserialize(deserializer)?;
    Ok(value.as_f64().filter(|percent| {
        *percent == 0.0 || pa_types::compaction::is_valid_threshold_percent(*percent)
    }))
}

/// `number | "unlimited"` autonomous limit.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum AutonomousLimitSetting {
    Number(f64),
    Unlimited(String),
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CompactionSettings {
    pub enabled: Option<bool>,
    /// Percentage ceiling for automatic compaction; invalid values behave as unset.
    #[serde(default, deserialize_with = "deserialize_threshold_percent")]
    pub threshold_percent: Option<f64>,
    pub reserve_tokens: Option<u64>,
    pub keep_recent_tokens: Option<u64>,
    pub agent_callable: Option<bool>,
    /// What replaces the compacted turns; unset means `summary`.
    pub strategy: Option<CompactionStrategySetting>,
    /// Percentage of the automatic compaction point at which the summary starts in the
    /// background; unset is 85, `0` turns background compaction off, and any other value
    /// outside 1-100 behaves as unset.
    #[serde(default, deserialize_with = "deserialize_background_percent")]
    pub background_percent: Option<f64>,
    /// Whether a compaction uses the provider's own compaction where the session model's
    /// provider serves it; unset is on, and the session's own summary stays the fallback.
    pub native: Option<bool>,
}

/// `compaction.strategy`: what stands in for the turns a compaction removes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum CompactionStrategySetting {
    /// A model-written summary (the default).
    Summary,
    /// A stub built from the removed rows, with no model call
    /// (`session_engine::compaction_stub`).
    Stub,
}

/// `contextThinning`: the request-view thinning of aged tool results
/// (`session_engine::context_thinning`); unset fields take its defaults.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ContextThinningSettings {
    /// Off when unset: thinning rewrites already-sent results, which
    /// re-sends the request from there as uncached input.
    pub enabled: Option<bool>,
    /// Estimated context share (percent of the window) past which aged results thin.
    pub threshold_percent: Option<f64>,
    /// Estimated tokens past which aged results thin when that comes before the percentage
    /// (a large window); 0 leaves the percentage alone.
    pub ceiling_tokens: Option<u64>,
    /// Newest tool rounds always kept whole.
    pub keep_recent_rounds: Option<u64>,
    /// Results at or under this many characters are never thinned.
    pub min_chars: Option<u64>,
}

/// `spendLine`: the line each `eval` result gains with the turn's elapsed time, model
/// requests, tool calls and context fill (`session_engine::spend_line`); unset fields take its
/// defaults.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SpendLineSettings {
    /// On when unset.
    pub enabled: Option<bool>,
    /// Tool calls one turn may make before the turn ends at the result that reaches it; unset
    /// for no budget.
    pub max_calls_per_turn: Option<u64>,
}

/// `costLimits`: hard spending caps in USD (`session_engine::cost_limits`). A model request is
/// refused before it starts once spend reaches a cap; unset (or not a positive number) is no cap.
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CostLimitsSettings {
    /// The root session's spend, its subagents' included.
    pub per_session: Option<f64>,
    /// The spend of every session under the sessions folder on the local calendar day.
    pub per_day: Option<f64>,
}

/// `contextEdits`: the model's edits of its own request view (`session_engine::context_edits`,
/// the kernel's `context-edit`).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ContextEditsSettings {
    /// On when unset.
    pub enabled: Option<bool>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BranchSummarySettings {
    pub reserve_tokens: Option<u64>,
    pub skip_prompt: Option<bool>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AutoRefineSettings {
    pub enabled: Option<bool>,
    /// Settled assistant turns between turn-triggered reviews (25 when unset).
    pub turn_interval: Option<u64>,
    pub compact: Option<bool>,
    pub cooldown_ms: Option<u64>,
    /// Review after every settled turn, without the cooldown: a reflection per turn, at the
    /// cost of one review call per turn (off when unset).
    pub every_turn: Option<bool>,
    /// Send the review and the refinement on the session's cached prompt instead of a request
    /// of their own (on when unset; `session_engine::refine_prefix`).
    pub shared_prefix: Option<bool>,
}

/// Retired quota-wait settings (`retry.provider.waitForUsage`), kept so
/// existing settings files still load. Nothing reads them: a quota-exhausted
/// turn fails at once with the provider's raw error; no session parks until
/// a reset or resumes on its own.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProviderWaitSettings {
    pub enabled: Option<bool>,
    pub base_delay_ms: Option<u64>,
    pub max_delay_ms: Option<u64>,
    pub max_attempts: Option<u64>,
    pub max_wait_ms: Option<u64>,
    pub pause_until_reset: Option<bool>,
    pub max_pause_ms: Option<u64>,
    pub max_parks: Option<u64>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProviderRetrySettings {
    pub timeout_ms: Option<u64>,
    pub max_retry_delay_ms: Option<u64>,
    pub wait_for_usage: Option<ProviderWaitSettings>,
}

/// Retired provider-failover settings (`retry.failover`), kept so existing
/// settings files still load. Nothing reads them: a session never moves to
/// another provider on its own (no cross-provider failover), and retries
/// stay on the session's provider under the `retry` schedule.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RetryFailoverSettings {
    pub enabled: Option<bool>,
    pub max_retries: Option<u64>,
    pub base_delay_ms: Option<u64>,
    pub max_delay_ms: Option<u64>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RetrySettings {
    pub enabled: Option<bool>,
    pub max_retries: Option<u64>,
    pub base_delay_ms: Option<u64>,
    pub failover: Option<RetryFailoverSettings>,
    pub provider: Option<ProviderRetrySettings>,
}

/// `providerLimits.<provider-id>`: one provider's request limits across the process.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProviderLimitSettings {
    /// The most requests to the provider in flight at once, over every session and subagent
    /// in the process; more wait their turn, first come first served. Unset (or `0`) means no
    /// cap beyond the adaptive admission controller.
    pub max_concurrent: Option<u32>,
}

/// `loopGuard`: the stream loop guard, which cuts a model stream that starts repeating itself
/// and nudges a model that re-runs the same tool call round after round.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LoopGuardSettings {
    /// Unset means on.
    pub enabled: Option<bool>,
    /// Unset means `auto`.
    pub sensitivity: Option<LoopGuardSensitivity>,
}

/// How closely the loop guard watches streamed output.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LoopGuardSensitivity {
    /// The model family's default: off for Claude, `semantic` for the Gemini, `DeepSeek` and
    /// Grok families, `exact` for every other model.
    Auto,
    /// Exact back-to-back repeats only.
    Exact,
    /// Exact repeats plus near-duplicate and stalled paragraphs.
    Semantic,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TerminalSettings {
    pub show_images: Option<bool>,
    pub clear_on_shrink: Option<bool>,
    pub show_terminal_progress: Option<bool>,
    pub fullscreen_mouse: Option<bool>,
    /// Unset means `off`.
    pub notify_on_turn_end: Option<TurnEndNotification>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ImageSettings {
    pub auto_resize: Option<bool>,
    pub block_images: Option<bool>,
    /// `maxInContext`: the most images one request carries, below the provider's own limit; the
    /// oldest beyond it stand as a placeholder in the request (the transcript keeps them).
    pub max_in_context: Option<u64>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ThinkingBudgetsSettings {
    pub minimal: Option<u64>,
    pub low: Option<u64>,
    pub medium: Option<u64>,
    pub high: Option<u64>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AutonomousSettings {
    pub max_continuations: Option<AutonomousLimitSetting>,
    pub max_turns: Option<AutonomousLimitSetting>,
    pub max_tokens: Option<AutonomousLimitSetting>,
    pub timeout_ms: Option<AutonomousLimitSetting>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarkdownSettings {
    pub code_block_indent: Option<String>,
    pub mermaid: Option<MermaidRenderingMode>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BundledSkillsSettings {
    pub websearch: Option<bool>,
}

/// `webSearchProvider`: the provider `web.search()` and the bundled
/// websearch skill use (`auto`, the default, or one engine id); the catalog
/// lives with the native engine.
pub use crate::web_search::WebSearchProvider;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WarningSettings {
    pub anthropic_extra_usage: Option<bool>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgentTracesSettings {
    pub enabled: Option<bool>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TelemetrySettings {
    pub enabled: Option<bool>,
    pub notice_shown: Option<bool>,
    /// Local JSONL mirror at `<agentDir>/telemetry.jsonl` (default on:
    /// user-observable transparency).
    pub local_mirror: Option<bool>,
}

/// `web` (global settings only): how the kernel's web functions present
/// themselves to the sites they reach.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebSettings {
    pub crawl: Option<WebCrawlSettings>,
}

/// `web.crawl`: the identity `web-crawl` crawls with. Read from the global
/// scope at each crawl, so a change takes effect for the next crawl; the
/// model cannot turn any of it on, and neither can a project's settings.
/// Unset, a crawl obeys robots.txt and announces itself as Prime Agent.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebCrawlSettings {
    /// Obey the site's robots.txt (unset means on).
    pub respect_robots_txt: Option<bool>,
    /// The `User-Agent` every crawl request sends instead of Prime Agent's.
    pub user_agent: Option<String>,
    /// Send a different real browser's `User-Agent` on each request
    /// (ignored when `userAgent` is set).
    pub rotate_user_agent: Option<bool>,
    /// Extra request headers, sent only to the crawled site's hosts.
    pub headers: Option<std::collections::BTreeMap<String, String>>,
    /// A `Cookie` header value (`a=1; b=2`), sent only to the crawled
    /// site's hosts.
    pub cookies: Option<String>,
    /// Proxies requests go through (`http://`, `https://`, `socks5://`,
    /// `socks5h://`); with more than one, each request takes the next.
    pub proxies: Option<Vec<String>>,
    /// A rendered crawl hides that the browser is automated.
    pub stealth: Option<bool>,
    /// A rendered crawl presents a consistent real-browser fingerprint.
    pub fingerprint: Option<bool>,
    /// HTTP Basic credentials a plain crawl sends to the crawled site's
    /// hosts.
    pub auth: Option<WebCrawlCredentials>,
    /// The model `web-automate` drives the browser with; unset, it is off.
    pub ai: Option<WebCrawlAiSettings>,
}

/// `web.crawl.ai`: the OpenAI-compatible chat-completions endpoint and model
/// spider's browser automation calls, and the configured provider whose
/// credential it sends. The key itself never appears here: it is resolved
/// from the user's provider credentials at each call.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebCrawlAiSettings {
    /// The full chat-completions URL (`https://api.openai.com/v1/chat/completions`).
    pub endpoint: Option<String>,
    pub model: Option<String>,
    /// The provider id whose credential is sent (`openai`, `openrouter`);
    /// unset sends none (a local endpoint).
    pub key_from: Option<String>,
}

/// `web.crawl.auth`: a username and password.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebCrawlCredentials {
    pub username: String,
    pub password: String,
}

/// `cacheRetention`: the prompt-cache lifetime requested from providers with
/// explicit cache markers. `short` (the default) is the provider's default
/// lifetime (five minutes on Anthropic, writes at 1.25x input); `long` asks
/// for the extended one (one hour, writes at 2x input). The
/// `PI_CACHE_RETENTION` environment variable overrides it.
/// `todoEager`: how strongly a root session is asked to set a todo list before its work.
/// `default` leaves it to the usage rules (a list for work with 3+ steps); `preferred` asks for a
/// phased list in the first cell; `always` requires one there, and a run whose first cell leaves
/// no open list is reminded at once.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum TodoEagerSetting {
    #[default]
    Default,
    Preferred,
    Always,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum CacheRetentionSetting {
    Short,
    Long,
}

/// `cacheWarming`: when a session keeps its prompt cache alive by re-sending
/// its last request (one output token) shortly before the cache entry
/// expires, and only when the expected saving clears the policy threshold.
/// `active` (the default) warms while the next request is near-certain: a
/// tool, a background `bash()` job, or a subagent is still running, or a
/// subagent waits on its parent. `idle` also warms an idle session, weighted
/// by the low chance of a next turn. `off` never warms.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum CacheWarmingSetting {
    Off,
    Active,
    Idle,
}

/// How much of the MCP tool catalog the system prompt carries
/// (`mcpPromptDocs`): `off` names the enabled servers only, `catalog` (the
/// default) also each kept server's functions, `full` their keywords and a
/// line of each tool's description too.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum McpPromptDocsSetting {
    Off,
    Catalog,
    Full,
}

/// The yield window for the model's kernel cells before a project's window
/// is learned (and the previous fixed default): 60 seconds.
pub const DEFAULT_CELL_TIMEOUT_MS: u64 = 60_000;

/// The settings document: every known field optional; unknown keys preserved.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Settings {
    pub onboarding_shown: Option<bool>,
    pub onboarding_completed: Option<bool>,
    pub default_provider: Option<String>,
    pub default_model: Option<String>,
    pub subagent_default_model: Option<String>,
    /// The most subagents of the daemon running a turn at once (global
    /// settings only); more wait their turn, first come first served. A
    /// subagent waiting on other agents (its children's results, a
    /// message) runs none and holds no place. Unset, 16; `0` means no
    /// cap.
    pub subagent_max_concurrent: Option<u32>,
    pub recent_models: Option<Vec<String>>,
    /// The `/model` picker's favorites (`provider/id` keys, in the order they were added).
    pub favorite_models: Option<Vec<String>>,
    pub auxiliary_model: Option<String>,
    pub default_thinking_level: Option<ThinkingLevelSetting>,
    pub default_service_tier: Option<String>,
    pub rlm_max_depth: Option<u64>,
    /// `number | "off" | "none"`; raw JSON because the TS getter validates at access time.
    pub idle_eviction_minutes: Option<serde_json::Value>,
    pub transport: Option<TransportSetting>,
    pub steering_mode: Option<QueueModeSetting>,
    pub follow_up_mode: Option<QueueModeSetting>,
    pub theme: Option<String>,
    pub compaction: Option<CompactionSettings>,
    pub context_thinning: Option<ContextThinningSettings>,
    pub spend_line: Option<SpendLineSettings>,
    // Boxed: a settings manager keeps five `Settings`, and a session build's future carries
    // several managers on the session thread's stack (see
    // `create_session_stays_within_its_stack_budget`).
    pub cost_limits: Option<Box<CostLimitsSettings>>,
    pub context_edits: Option<ContextEditsSettings>,
    pub auto_refine: Option<AutoRefineSettings>,
    /// Master switch for harness creation and context loading; unset preserves enabled behavior.
    pub harness_refinements: Option<bool>,
    pub agent_traces: Option<AgentTracesSettings>,
    pub telemetry: Option<TelemetrySettings>,
    pub branch_summary: Option<BranchSummarySettings>,
    pub retry: Option<RetrySettings>,
    pub provider_backup_model: Option<String>,
    /// Model ("provider/model-id" or a bare model id) that serves turns attaching images when the
    /// session model does not accept image input. Default: none - image turns on a text-only model
    /// fail with a configuration hint instead of silently dropping the images.
    pub image_model: Option<String>,
    /// Fixed yield window for the model's kernel cells, in milliseconds
    /// (`0` disables). Unset, the window is learned per project from recent
    /// cells (starting at [`DEFAULT_CELL_TIMEOUT_MS`]). A cell running
    /// longer continues in the background, never stopped for time; the model
    /// can pass a per-call `timeout` instead. Daemonless sessions never use
    /// it: their cells run to the end in the call. The key keeps the name
    /// settings files already carry.
    #[serde(rename = "pythonCellTimeoutMs")]
    pub cell_timeout_ms: Option<u64>,
    /// The most steps of Scheme computation one kernel cell may take before
    /// it is stopped, keeping what it printed (`0`: no budget). Unset, 500
    /// billion: several minutes of pure computation at the least. A step is a
    /// tick of the engine's timer, about one procedure call or loop
    /// iteration; time a cell waits in a kernel function takes none. The
    /// model can change it for its session with `session-info "step-budget"`.
    pub kernel_cell_step_budget: Option<u64>,
    /// The most host requests (web reads and searches, MCP calls, model
    /// calls) one kernel fan-out (`par-map`, `par`) has in flight at once.
    /// Unset, 8; `1` sends them one after another, as a plain loop does.
    pub kernel_host_concurrency: Option<u32>,
    /// Whether the background commands one kernel cell started are told
    /// together in one `[jobs-done]` notice once the last of them ends.
    /// Unset or `true`, they are; `false` gives each its own `[bash-done]`
    /// notice as it ends, as before scopes. Either way they stop with their
    /// cell.
    pub kernel_merged_job_notices: Option<bool>,
    /// Whether an `eval` cell starts as soon as its own tool-call block has
    /// streamed, while the model still streams the rest of its message
    /// (`pa_agent::agent_loop::ToolStart::AtBlockEnd`). Unset or `true`, it
    /// does; `false` starts the message's calls once it has ended.
    pub speculative_launch: Option<bool>,
    /// Whether a kernel cell's result longer than `autoDelegateLargeReadsTokens`
    /// reaches the model as a summary a read-only reader (one `rlm-query` on
    /// the session's model, billed to it) wrote, with the handle that reads
    /// the whole result. Unset or `false`, it does not.
    pub auto_delegate_large_reads: Option<bool>,
    /// The size, in estimated tokens, past which `autoDelegateLargeReads`
    /// summarizes a cell's result. Unset, 8,000.
    pub auto_delegate_large_reads_tokens: Option<u64>,
    pub autonomous: Option<AutonomousSettings>,
    /// Custom shell that runs every kernel `bash()` and user-bash command as
    /// `<shell> -c <command>`: an absolute path to an existing executable,
    /// validated once at session start (a bad value fails session creation
    /// naming this setting). Setting it selects a shell process for the
    /// kernel's `bash` unless `shell` says `"builtin"`. Only global settings
    /// can select this executable.
    pub shell_path: Option<String>,
    /// What runs the kernel's `bash` commands: `"builtin"` (Prime Agent's
    /// own shell and utilities, inside the process) or `"system"` (a shell
    /// process per command: `shellPath`, or the platform's default shell).
    /// Unset, the built-in shell is used on every platform, unless
    /// `shellPath` is set. Only global settings select it.
    pub shell: Option<String>,
    /// Where session transcripts are kept: `"sqlite"` (the default: one
    /// database, `<agent dir>/agent.db`, which imports the JSONL session
    /// files on its own) or `"file"` (one JSONL file per session, as before
    /// the database; kept for one release as the way back). Read once when
    /// the process starts. Only global settings select it.
    pub transcript_store: Option<String>,
    /// The engine an earlier release's Scheme kernel ran on (`"chez"` or
    /// `"steel"`). The kernel runs on Chez whatever it says: the key still
    /// loads, so a settings file that names it keeps working, and the
    /// process's log says once, as a session starts, that it is ignored.
    /// Only global settings are read for it.
    pub kernel_backend: Option<String>,
    /// The daemon an earlier release started (`"supervisor"`: the old
    /// daemon). This release starts the runtime daemon whatever it says: the
    /// key still loads, so a settings file that names it keeps working, and
    /// the runtime daemon logs a notice at each boot while the global
    /// settings say `"supervisor"`.
    pub daemon: Option<String>,
    pub quiet_startup: Option<bool>,
    pub shell_command_prefix: Option<String>,
    pub npm_command: Option<Vec<String>>,
    /// Execution reads this from global settings only; project overrides are ignored.
    pub mcp_servers: Option<serde_json::Map<String, serde_json::Value>>,
    /// Extra local MCP service-catalog files (~-relative allowed), merged after the
    /// compiled built-ins; first source wins per id, and no bundled id can be shadowed.
    /// Read from global settings only, like executable MCP server configuration.
    pub mcp_catalog_sources: Option<Vec<String>>,
    /// How much of the MCP tool catalog the system prompt carries
    /// (see [`McpPromptDocsSetting`]); unset means `catalog`.
    pub mcp_prompt_docs: Option<McpPromptDocsSetting>,
    pub packages: Option<Vec<serde_json::Value>>,
    pub skills: Option<Vec<String>>,
    pub prompts: Option<Vec<String>>,
    pub themes: Option<Vec<String>>,
    pub enable_skill_commands: Option<bool>,
    pub bundled_skills: Option<BundledSkillsSettings>,
    /// Read from global settings only, like the stored keys it selects between.
    pub web_search_provider: Option<WebSearchProvider>,
    pub enable_builtin_skills: Option<bool>,
    pub terminal: Option<TerminalSettings>,
    pub images: Option<ImageSettings>,
    pub enabled_models: Option<Vec<String>>,
    /// Rust-only daemon-level model allowlist: a model outside fails loudly instead
    /// of resolving, with no fallback. `None` is unrestricted.
    pub allowed_models: Option<Vec<String>>,
    pub tree_filter_mode: Option<String>,
    /// `chatDetail`: the conversation-detail level Ctrl+O cycles and persists
    /// ("overview"/"details"/"all"); `None` reads as the `overview` startup level.
    pub chat_detail: Option<String>,
    pub thinking_budgets: Option<ThinkingBudgetsSettings>,
    pub editor_padding_x: Option<u64>,
    /// How many times the user has used the key the empty composer's self-retiring hint
    /// names; the hint stops showing once the count reaches its retirement threshold.
    pub composer_hint_uses: Option<u64>,
    pub autocomplete_max_visible: Option<u64>,
    pub show_hardware_cursor: Option<bool>,
    /// Typing `:name` in the prompt editor suggests matching emoji (unset means on).
    pub emoji_shortcodes: Option<bool>,
    pub markdown: Option<MarkdownSettings>,
    pub warnings: Option<WarningSettings>,
    pub session_dir: Option<String>,
    /// Log per-request provider timing phases to the diagnostic log
    /// (unset means OFF, exactly the TS default).
    pub request_timing: Option<bool>,
    /// Append a directory's AGENTS.md (or CLAUDE.md) below the working directory to the
    /// conversation the first time a cell reads or edits a file under it (unset means on).
    pub nested_context_files: Option<bool>,
    /// A root turn that ends with open todo items is reminded of them and continues (unset means
    /// on).
    pub todo_reminders: Option<bool>,
    /// The most turn-end todo reminders one prompt gets (unset means 3).
    pub todo_reminders_max: Option<u32>,
    /// How strongly a root session is asked to set a todo list first (unset means `default`).
    pub todo_eager: Option<TodoEagerSetting>,
    pub cache_retention: Option<CacheRetentionSetting>,
    pub cache_warming: Option<CacheWarmingSetting>,
    /// `geminiExplicitCache`: Gemini 3 and 2.5 on the Gemini API keep the system prompt and tool
    /// definitions in an explicit cache entry per session (unset means on; `false` sends every
    /// request uncached).
    pub gemini_explicit_cache: Option<bool>,
    /// The stream loop guard (unset means on, at each model family's default sensitivity).
    pub loop_guard: Option<LoopGuardSettings>,
    /// Lets the kernel's `checkpoint.restore` put the workspace back to a checkpoint the
    /// session took, after the user confirms (unset means on). Global settings only.
    pub repl_can_restore_checkpoints: Option<bool>,
    /// Lets the kernel's `model.set_effort(...)` change the session's thinking level (unset
    /// means on; `false` turns it off, since it changes cost). Read from the global scope only.
    pub repl_can_change_effort: Option<bool>,
    /// `providerLimits`: per-provider request limits, keyed by provider id (see
    /// [`ProviderLimitSettings`]). Read from the global scope only, as each session starts.
    pub provider_limits: Option<std::collections::BTreeMap<String, ProviderLimitSettings>>,
    /// Masks secret-like values (tokens, keys, env-style `NAME=value` secrets, the
    /// credentials in auth.json) in what a cell hands back to the model (unset means on).
    /// Read from the global scope only.
    pub mask_secrets: Option<bool>,
    /// `web`: the web functions' identity settings. Read from the global
    /// scope only.
    pub web: Option<WebSettings>,
    /// Unknown keys survive load/save round-trips (forward compatibility).
    #[serde(flatten, skip_serializing_if = "serde_json::Map::is_empty")]
    pub extra: serde_json::Map<String, serde_json::Value>,
}
