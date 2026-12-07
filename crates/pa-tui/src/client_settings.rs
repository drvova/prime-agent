//! The client-settings seam: pa-tui depends on pa-types only, so
//! interactive commands that read or persist user settings call this
//! trait; the composition root (pa-cli) implements it over the real
//! settings manager. Setters persist the global scope.

use anyhow::Result;

/// The current choices `/profile new <name>` saves: the session's model and the account each
/// multi-credential provider serves it with (a credential label, or `default`).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ProfileChoices {
    pub provider: Option<String>,
    pub model: Option<String>,
    pub accounts: std::collections::BTreeMap<String, String>,
}

/// The tray values the last attach confirmed, kept beside the settings so the next launch's
/// first frame draws them before the daemon answers (dimmed until its attach confirms them):
/// the model, its thinking level and service tier, and the context pill's reading.
#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PrepaintChrome {
    pub model_id: Option<String>,
    pub model_provider: Option<String>,
    pub thinking_suffix: Option<String>,
    pub service_tier: Option<String>,
    pub context_tokens: Option<u64>,
    pub context_window: Option<u64>,
}

/// The client-process settings seam. Getters return the stored value (or the documented default
/// when the store has none); setters persist the global scope and report a refused save as the
/// error. Implementations answer getters from local state: the interactive surface reads some of
/// them before its first frame.
pub trait ClientSettings: Send + Sync {
    /// The tray values the last attach recorded ([`Self::record_prepaint_chrome`]), read for the
    /// first frame: `None` when nothing was recorded or the record is unreadable. Answers from
    /// memory; the first frame never waits on it.
    fn prepaint_chrome(&self) -> Option<PrepaintChrome> {
        None
    }
    /// Record the tray values an attach confirmed for the next launch's first frame. Called off
    /// the paint path; a failed write is dropped (the next launch draws the plain chrome).
    fn record_prepaint_chrome(&self, _chrome: &PrepaintChrome) {}

    /// The stored profiles' names, sorted.
    fn profiles(&self) -> Vec<String> {
        Vec::new()
    }
    /// Save `choices` as the profile `name` (created or replaced).
    ///
    /// # Errors
    /// Returns an error for an invalid name, an unknown account label, or a failed store.
    fn save_profile(&self, _name: &str, _choices: &ProfileChoices) -> Result<()> {
        anyhow::bail!("Profiles are unavailable")
    }

    /// Master harness refinement switch, enabled by default.
    fn harness_refinements(&self) -> bool {
        true
    }
    /// Persist the master harness refinement switch.
    ///
    /// # Errors
    /// Returns an error if the settings store fails or is unavailable.
    fn set_harness_refinements(&self, _enabled: bool) -> Result<()> {
        anyhow::bail!("Harness refinement settings are unavailable")
    }

    /// `compaction.strategy` (`summary` or `stub`; default `summary`).
    fn compaction_strategy(&self) -> String {
        "summary".to_string()
    }
    /// Persists `compaction.strategy` to the global scope.
    ///
    /// # Errors
    /// Returns an error for an unknown strategy or if the settings store fails or is unavailable.
    fn set_compaction_strategy(&self, _strategy: &str) -> Result<()> {
        anyhow::bail!("Compaction settings are unavailable")
    }

    /// `autoRefine.everyTurn`: a harness review after every settled turn (default off).
    fn auto_refine_every_turn(&self) -> bool {
        false
    }
    /// Persists `autoRefine.everyTurn` to the global scope.
    ///
    /// # Errors
    /// Returns an error if the settings store fails or is unavailable.
    fn set_auto_refine_every_turn(&self, _enabled: bool) -> Result<()> {
        anyhow::bail!("Auto-refine settings are unavailable")
    }
    /// `autoRefine.sharedPrefix` (default on): auto-refine reviews reuse the session's cached
    /// prompt.
    fn auto_refine_shared_prefix(&self) -> bool {
        true
    }
    /// Persists `autoRefine.sharedPrefix` to the global scope.
    ///
    /// # Errors
    /// Returns an error if the settings store fails or is unavailable.
    fn set_auto_refine_shared_prefix(&self, _enabled: bool) -> Result<()> {
        anyhow::bail!("Auto-refine settings are unavailable")
    }

    /// `webSearchProvider` (`auto` or an engine id; default `auto`): the
    /// provider web search uses in new sessions.
    fn web_search_provider(&self) -> String {
        "auto".to_string()
    }
    /// Persist the web search provider globally.
    ///
    /// # Errors
    /// Returns an error for an unknown provider or a failed or unavailable store.
    fn set_web_search_provider(&self, _provider: &str) -> Result<()> {
        anyhow::bail!("Web search settings are unavailable")
    }

    /// Automatic compaction percentage ceiling; output headroom may trigger earlier.
    fn compaction_threshold_percent(&self) -> f64;
    /// Persist the percentage globally.
    ///
    /// # Errors
    /// Returns an error for invalid percentages or failed persistence.
    fn set_compaction_threshold_percent(&self, percent: f64) -> Result<()>;
    /// `theme` (TS `getTheme`/`setTheme`).
    fn theme(&self) -> Option<String>;
    /// Persists `theme` to the global scope.
    ///
    /// # Errors
    ///
    /// Returns `Err` when the settings store fails.
    fn set_theme(&self, theme: &str) -> Result<()>;
    /// `terminal.showImages` (TS default true).
    fn show_images(&self) -> bool;
    /// Persists `terminal.showImages` to the global scope.
    ///
    /// # Errors
    ///
    /// Returns `Err` when the settings store fails.
    fn set_show_images(&self, enabled: bool) -> Result<()>;
    /// `terminal.clearOnShrink` (TS default false).
    fn clear_on_shrink(&self) -> bool;
    /// Persists `terminal.clearOnShrink` to the global scope.
    ///
    /// # Errors
    ///
    /// Returns `Err` when the settings store fails.
    fn set_clear_on_shrink(&self, enabled: bool) -> Result<()>;
    /// `terminal.showTerminalProgress` (TS default false).
    fn show_terminal_progress(&self) -> bool;
    /// Persists `terminal.showTerminalProgress` to the global scope.
    ///
    /// # Errors
    ///
    /// Returns `Err` when the settings store fails.
    fn set_show_terminal_progress(&self, enabled: bool) -> Result<()>;
    /// `terminal.notifyOnTurnEnd` (`off`/`bell`/`notification`; default `off`): what an
    /// unfocused terminal is sent when a run ends or a question opens.
    fn notify_on_turn_end(&self) -> String {
        "off".to_string()
    }
    /// Persists `terminal.notifyOnTurnEnd` to the global scope.
    ///
    /// # Errors
    ///
    /// Returns `Err` for an unknown value or a failed or unavailable store.
    fn set_notify_on_turn_end(&self, _signal: &str) -> Result<()> {
        anyhow::bail!("Turn-end notification settings are unavailable")
    }
    /// `images.autoResize` (TS default true).
    fn image_auto_resize(&self) -> bool;
    /// Persists `images.autoResize` to the global scope.
    ///
    /// # Errors
    ///
    /// Returns `Err` when the settings store fails.
    fn set_image_auto_resize(&self, enabled: bool) -> Result<()>;
    /// `images.blockImages` (TS default false).
    fn block_images(&self) -> bool;
    /// Persists `images.blockImages` to the global scope.
    ///
    /// # Errors
    ///
    /// Returns `Err` when the settings store fails.
    fn set_block_images(&self, blocked: bool) -> Result<()>;
    /// `imageModel` ("provider/model-id" or a bare id; unset by default),
    /// read-only for the paste-time hint.
    fn image_model(&self) -> Option<String>;
    /// `enableSkillCommands` (TS default true).
    fn enable_skill_commands(&self) -> bool;
    /// Persists `enableSkillCommands` to the global scope.
    ///
    /// # Errors
    ///
    /// Returns `Err` when the settings store fails.
    fn set_enable_skill_commands(&self, enabled: bool) -> Result<()>;
    /// `enableBuiltinSkills` (TS default true).
    fn enable_builtin_skills(&self) -> bool;
    /// Persists `enableBuiltinSkills` to the global scope.
    ///
    /// # Errors
    ///
    /// Returns `Err` when the settings store fails.
    fn set_enable_builtin_skills(&self, enabled: bool) -> Result<()>;
    /// `showHardwareCursor` (TS default false).
    fn show_hardware_cursor(&self) -> bool;
    /// Persists `showHardwareCursor` to the global scope.
    ///
    /// # Errors
    ///
    /// Returns `Err` when the settings store fails.
    fn set_show_hardware_cursor(&self, enabled: bool) -> Result<()>;
    /// `emojiShortcodes` (default true).
    fn emoji_shortcodes(&self) -> bool {
        true
    }
    /// Persists `emojiShortcodes` to the global scope.
    ///
    /// # Errors
    ///
    /// Returns `Err` when the settings store fails or is unavailable.
    fn set_emoji_shortcodes(&self, _enabled: bool) -> Result<()> {
        anyhow::bail!("Emoji shortcode settings are unavailable")
    }
    /// `editorPaddingX` (TS default 0).
    fn editor_padding_x(&self) -> u64;
    /// Persists `editorPaddingX` to the global scope.
    ///
    /// # Errors
    ///
    /// Returns `Err` when the settings store fails.
    fn set_editor_padding_x(&self, padding: u64) -> Result<()>;
    /// `autocompleteMaxVisible` (default 8).
    fn autocomplete_max_visible(&self) -> u64;
    /// Persists `autocompleteMaxVisible` to the global scope.
    ///
    /// # Errors
    ///
    /// Returns `Err` when the settings store fails.
    fn set_autocomplete_max_visible(&self, max_visible: u64) -> Result<()>;
    /// `quietStartup` (TS default false).
    fn quiet_startup(&self) -> bool;
    /// Persists `quietStartup` to the global scope.
    ///
    /// # Errors
    ///
    /// Returns `Err` when the settings store fails.
    fn set_quiet_startup(&self, quiet: bool) -> Result<()>;
    /// `idleEvictionMinutes` wire form (a number or `off`).
    fn idle_eviction_minutes(&self) -> String;
    /// Persists the `idleEvictionMinutes` wire form to the global scope.
    ///
    /// # Errors
    ///
    /// Returns `Err` when the settings store fails.
    fn set_idle_eviction_minutes(&self, value: &str) -> Result<()>;
    /// `markdown.mermaid` (`off`/`final`/`streaming`).
    fn mermaid_rendering_mode(&self) -> String;
    /// Persists `markdown.mermaid` to the global scope.
    ///
    /// # Errors
    ///
    /// Returns `Err` when the settings store fails.
    fn set_mermaid_rendering_mode(&self, mode: &str) -> Result<()>;
    /// `treeFilterMode` (`default`/`no-tools`/`user-only`/`labeled-only`/`all`).
    fn tree_filter_mode(&self) -> String;
    /// Persists `treeFilterMode` to the global scope.
    ///
    /// # Errors
    ///
    /// Returns `Err` when the settings store fails.
    fn set_tree_filter_mode(&self, mode: &str) -> Result<()>;
    /// `defaultServiceTier` (default "default"): the wire name of the
    /// persisted default tier.
    fn default_service_tier(&self) -> String;
    /// Persists the wire name to the global scope.
    ///
    /// # Errors
    ///
    /// Returns `Err` when the tier name is not a known service tier or
    /// the settings store fails.
    fn set_default_service_tier(&self, tier: &str) -> Result<()>;
    /// `chatDetail` (`overview`/`details`/`all`; TS #2709 default
    /// `details`): the conversation-detail level the chat starts at.
    /// `chatDetail` (`overview`/`details`/`all`; the default reads as
    /// `overview`, the collapse mode): the conversation-detail level the
    /// chat starts at.
    fn chat_detail(&self) -> String;
    /// Persists `chatDetail` to the global scope.
    ///
    /// # Errors
    ///
    /// Returns `Err` when the settings store fails.
    fn set_chat_detail(&self, detail: &str) -> Result<()>;
    /// `warnings.anthropicExtraUsage` (TS default true).
    fn warnings_anthropic_extra_usage(&self) -> bool;
    /// Persists `warnings.anthropicExtraUsage` to the global scope.
    ///
    /// # Errors
    ///
    /// Returns `Err` when the settings store fails.
    fn set_warnings_anthropic_extra_usage(&self, enabled: bool) -> Result<()>;
    /// The `/telemetry status` report: on or off and why, the endpoint,
    /// and the installation id.
    fn telemetry_status(&self) -> String;
    /// Persists `telemetry.enabled` (the TS key) and returns the report
    /// after the write (it names an environment variable or project
    /// setting that still decides).
    ///
    /// # Errors
    ///
    /// Returns `Err` when opening or persisting the settings
    /// store fails.
    fn set_telemetry_enabled(&self, enabled: bool) -> Result<String>;
    /// Whether the first-run telemetry disclosure is due in this
    /// interactive view (TS agent-session-services: telemetry enabled,
    /// onboarding already shown, notice not yet shown). Defaults to
    /// false: a client without the disclosure surface never shows it.
    #[must_use]
    fn telemetry_notice_due(&self) -> bool {
        false
    }
    /// How many times the empty composer's self-retiring hint key was used (settings
    /// `composerHintUses`). Defaults to `u64::MAX`: a client without the store never shows the
    /// hint.
    #[must_use]
    fn composer_hint_uses(&self) -> u64 {
        u64::MAX
    }
    /// Persist the hint-key use count (the caller saves one count at a time, and only a count
    /// above the stored one).
    ///
    /// # Errors
    ///
    /// Returns `Err` when opening or persisting the settings store fails.
    fn set_composer_hint_uses(&self, _uses: u64) -> Result<()> {
        Ok(())
    }
    /// The favorite models (settings `favoriteModels`, `provider/id` keys in the order they were
    /// added): the `/model` picker lists them first. Defaults to none: a client without the store
    /// has no favorites.
    #[must_use]
    fn favorite_models(&self) -> Vec<String> {
        Vec::new()
    }
    /// Persist the whole favorite-model list.
    ///
    /// # Errors
    ///
    /// Returns `Err` when the store is unavailable or the save fails.
    fn set_favorite_models(&self, _models: &[String]) -> Result<()> {
        anyhow::bail!("Model favorites are unavailable")
    }
    /// Persist `provider`/`model` as the default for new sessions (settings `defaultProvider` and
    /// `defaultModel`) without switching any session.
    ///
    /// # Errors
    ///
    /// Returns `Err` when the store is unavailable or the save fails.
    fn set_default_model(&self, _provider: &str, _model: &str) -> Result<()> {
        anyhow::bail!("Model defaults are unavailable")
    }
    /// Persist the notice-shown marker once the disclosure renders
    /// (TS `setTelemetryNoticeShown`).
    ///
    /// # Errors
    ///
    /// Returns `Err` when opening or persisting the settings
    /// store fails.
    fn set_telemetry_notice_shown(&self) -> Result<()> {
        Ok(())
    }
}
