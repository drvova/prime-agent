//! The interactive client-settings seam implementation: every call opens the
//! file-backed settings manager over the run's directories.

use anyhow::Result;
use std::path::PathBuf;
use std::sync::Arc;

use pa_tui::client_settings::ClientSettings;

/// The seam handle the interactive run carries.
#[derive(Clone)]
pub struct CliClientSettings {
    cwd: PathBuf,
    agent_dir: PathBuf,
}

impl CliClientSettings {
    pub fn new(cwd: PathBuf, agent_dir: PathBuf) -> Arc<Self> {
        Arc::new(Self { cwd, agent_dir })
    }

    fn manager(&self) -> pa_core::settings::SettingsManager {
        pa_core::settings::SettingsManager::create(&self.cwd, &self.agent_dir)
    }

    /// Run one setter on a fresh manager and report a refused save as the error. The manager
    /// keeps a value it could not persist (the global settings file did not load: malformed, or
    /// its lock held by another process) in memory, records a global-scope error and returns
    /// `Ok`; at this seam that is a refusal the menu must show, not a silent success. The last
    /// global-scope error is the save's own refusal, which names the load failure behind it.
    fn save(
        &self,
        set: impl FnOnce(&mut pa_core::settings::SettingsManager) -> Result<()>,
    ) -> Result<pa_core::settings::SettingsManager> {
        let mut manager = self.manager();
        set(&mut manager)?;
        let refused = manager
            .drain_errors()
            .into_iter()
            .rfind(|error| error.scope == pa_core::settings::SettingsScope::Global);
        match refused {
            Some(error) => Err(anyhow::anyhow!(error.message)),
            None => Ok(manager),
        }
    }
}

macro_rules! setting {
    ($get:ident, $set:ident, $getter:ident, $setter:ident, $ty:ty) => {
        fn $get(&self) -> $ty {
            self.manager().$getter()
        }

        fn $set(&self, value: $ty) -> Result<()> {
            self.save(|manager| manager.$setter(value)).map(drop)
        }
    };
}

macro_rules! str_setting {
    ($get:ident, $set:ident, $getter:ident, $setter:ident) => {
        fn $get(&self) -> String {
            self.manager().$getter().to_string()
        }

        fn $set(&self, value: &str) -> Result<()> {
            self.save(|manager| manager.$setter(value)).map(drop)
        }
    };
}

impl ClientSettings for CliClientSettings {
    fn profiles(&self) -> Vec<String> {
        pa_core::settings::list_profiles(&self.agent_dir)
    }

    fn save_profile(
        &self,
        name: &str,
        choices: &pa_tui::client_settings::ProfileChoices,
    ) -> Result<()> {
        let accounts = pa_core::auth::AuthAccounts::create(&self.agent_dir);
        let mut credentials = std::collections::BTreeMap::new();
        for (provider, label) in &choices.accounts {
            let id = if label == pa_core::settings::DEFAULT_CREDENTIAL {
                label.clone()
            } else {
                accounts
                    .list(provider)?
                    .into_iter()
                    .find(|account| account.label == *label)
                    .map(|account| account.id)
                    .ok_or_else(|| {
                        anyhow::anyhow!("no credential labelled '{label}' is stored for {provider}")
                    })?
            };
            credentials.insert(provider.clone(), id);
        }
        let mut settings = serde_json::Map::new();
        if let Some(provider) = &choices.provider {
            settings.insert("defaultProvider".into(), provider.clone().into());
        }
        if let Some(model) = &choices.model {
            settings.insert("defaultModel".into(), model.clone().into());
        }
        pa_core::settings::save_profile(
            &self.agent_dir,
            name,
            &pa_core::settings::Profile {
                version: 0,
                credentials,
                settings,
            },
        )
    }

    fn harness_refinements(&self) -> bool {
        self.manager().get_harness_refinements()
    }

    fn set_harness_refinements(&self, enabled: bool) -> Result<()> {
        let manager = self.save(|manager| manager.set_harness_refinements(enabled))?;
        // Adoption bookkeeping stays off the UI input/paint path.
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            let agent_dir = self.agent_dir.clone();
            runtime.spawn_blocking(move || {
                let client = pa_core::session_engine::telemetry::build_client(&manager, &agent_dir);
                let mut properties = pa_telemetry::Properties::new();
                properties.set("enabled", serde_json::json!(enabled));
                client.track("harness refinements changed", properties);
            });
        }
        Ok(())
    }

    fn compaction_threshold_percent(&self) -> f64 {
        self.manager().get_compaction_threshold_percent()
    }

    fn set_compaction_threshold_percent(&self, percent: f64) -> Result<()> {
        self.save(|manager| manager.set_compaction_threshold_percent(percent))?;
        let settings = self.clone();
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            runtime.spawn(async move {
                let manager = settings.manager();
                if crate::mode::telemetry_disabled(&manager) {
                    return;
                }
                let client =
                    pa_core::session_engine::telemetry::build_client(&manager, &settings.agent_dir);
                let mut properties = pa_telemetry::base_properties("interactive");
                properties.set("threshold_percent", serde_json::json!(percent));
                client.track("autocompact threshold changed", properties);
                let _ = client.shutdown().await;
            });
        }
        Ok(())
    }

    fn web_search_provider(&self) -> String {
        self.manager().get_web_search_provider().id().to_string()
    }

    fn set_web_search_provider(&self, provider: &str) -> Result<()> {
        let parsed: pa_core::settings::WebSearchProvider = serde_json::from_value(
            serde_json::Value::String(provider.to_string()),
        )
        .map_err(|error| anyhow::anyhow!("Invalid web search provider \"{provider}\": {error}"))?;
        self.save(|manager| manager.set_web_search_provider(parsed))?;
        let settings = self.clone();
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            runtime.spawn(async move {
                let manager = settings.manager();
                if crate::mode::telemetry_disabled(&manager) {
                    return;
                }
                let client =
                    pa_core::session_engine::telemetry::build_client(&manager, &settings.agent_dir);
                let mut properties = pa_telemetry::base_properties("interactive");
                properties.set("provider", serde_json::json!(parsed.id()));
                client.track("web search provider changed", properties);
                let _ = client.shutdown().await;
            });
        }
        Ok(())
    }

    fn theme(&self) -> Option<String> {
        self.manager().get_theme().map(str::to_string)
    }

    fn set_theme(&self, theme: &str) -> Result<()> {
        self.save(|manager| manager.set_theme(theme.to_string()))
            .map(drop)
    }

    fn default_service_tier(&self) -> String {
        // The wire name of the persisted default tier; "default" when
        // unset or unreadable.
        serde_json::to_value(self.manager().get_default_service_tier())
            .ok()
            .and_then(|value| value.as_str().map(str::to_string))
            .unwrap_or_else(|| "default".to_string())
    }

    fn set_default_service_tier(&self, tier: &str) -> Result<()> {
        let parsed: pa_types::ai::ServiceTier =
            serde_json::from_value(serde_json::Value::String(tier.to_string()))
                .map_err(|error| anyhow::anyhow!("Invalid service tier \"{tier}\": {error}"))?;
        self.save(|manager| manager.set_default_service_tier(parsed))
            .map(drop)
    }

    setting!(
        show_images,
        set_show_images,
        get_show_images,
        set_show_images,
        bool
    );
    setting!(
        clear_on_shrink,
        set_clear_on_shrink,
        get_clear_on_shrink,
        set_clear_on_shrink,
        bool
    );
    setting!(
        show_terminal_progress,
        set_show_terminal_progress,
        get_show_terminal_progress,
        set_show_terminal_progress,
        bool
    );
    setting!(
        image_auto_resize,
        set_image_auto_resize,
        get_image_auto_resize,
        set_image_auto_resize,
        bool
    );
    setting!(
        block_images,
        set_block_images,
        get_block_images,
        set_block_images,
        bool
    );

    fn image_model(&self) -> Option<String> {
        self.manager().get_image_model()
    }
    setting!(
        enable_skill_commands,
        set_enable_skill_commands,
        get_enable_skill_commands,
        set_enable_skill_commands,
        bool
    );
    setting!(
        enable_builtin_skills,
        set_enable_builtin_skills,
        get_enable_builtin_skills,
        set_enable_builtin_skills,
        bool
    );
    setting!(
        show_hardware_cursor,
        set_show_hardware_cursor,
        get_show_hardware_cursor,
        set_show_hardware_cursor,
        bool
    );
    setting!(
        emoji_shortcodes,
        set_emoji_shortcodes,
        get_emoji_shortcodes,
        set_emoji_shortcodes,
        bool
    );
    setting!(
        editor_padding_x,
        set_editor_padding_x,
        get_editor_padding_x,
        set_editor_padding_x,
        u64
    );
    setting!(
        composer_hint_uses,
        set_composer_hint_uses,
        get_composer_hint_uses,
        set_composer_hint_uses,
        u64
    );
    setting!(
        autocomplete_max_visible,
        set_autocomplete_max_visible,
        get_autocomplete_max_visible,
        set_autocomplete_max_visible,
        u64
    );
    setting!(
        quiet_startup,
        set_quiet_startup,
        get_quiet_startup,
        set_quiet_startup,
        bool
    );
    str_setting!(
        idle_eviction_minutes,
        set_idle_eviction_minutes,
        get_idle_eviction_minutes,
        set_idle_eviction_minutes
    );
    str_setting!(
        notify_on_turn_end,
        set_notify_on_turn_end,
        get_notify_on_turn_end,
        set_notify_on_turn_end
    );
    str_setting!(
        mermaid_rendering_mode,
        set_mermaid_rendering_mode,
        get_mermaid_rendering_mode,
        set_mermaid_rendering_mode
    );
    str_setting!(
        compaction_strategy,
        set_compaction_strategy,
        get_compaction_strategy,
        set_compaction_strategy
    );
    setting!(
        auto_refine_every_turn,
        set_auto_refine_every_turn,
        get_auto_refine_every_turn,
        set_auto_refine_every_turn,
        bool
    );
    setting!(
        auto_refine_shared_prefix,
        set_auto_refine_shared_prefix,
        get_auto_refine_shared_prefix,
        set_auto_refine_shared_prefix,
        bool
    );
    str_setting!(
        tree_filter_mode,
        set_tree_filter_mode,
        get_tree_filter_mode,
        set_tree_filter_mode
    );
    str_setting!(
        chat_detail,
        set_chat_detail,
        get_chat_detail,
        set_chat_detail
    );
    setting!(
        factory_enabled,
        set_factory_enabled,
        get_factory_enabled,
        set_factory_enabled,
        bool
    );
    setting!(
        warnings_anthropic_extra_usage,
        set_warnings_anthropic_extra_usage,
        get_warnings_anthropic_extra_usage,
        set_warnings_anthropic_extra_usage,
        bool
    );

    /// `updateChannel`: the settings enum's wire value; unset reads as
    /// `None`.
    fn update_channel(&self) -> Option<String> {
        let channel = self.manager().get_update_channel()?;
        Some(
            match channel {
                pa_core::settings::UpdateChannel::Stable => "stable",
                pa_core::settings::UpdateChannel::Nightly => "nightly",
            }
            .to_string(),
        )
    }

    fn set_update_channel(&self, channel: &str) -> Result<()> {
        let channel = match channel {
            "stable" => pa_core::settings::UpdateChannel::Stable,
            "nightly" => pa_core::settings::UpdateChannel::Nightly,
            _ => anyhow::bail!("unknown update channel: {channel}"),
        };
        self.manager().set_update_channel(channel)
    }

    fn effective_update_channel(&self, version: &str) -> String {
        let preferred = self
            .manager()
            .get_update_channel()
            .map(|channel| match channel {
                pa_core::settings::UpdateChannel::Stable => {
                    pa_core::update::version::UpdateChannel::Stable
                }
                pa_core::settings::UpdateChannel::Nightly => {
                    pa_core::update::version::UpdateChannel::Nightly
                }
            });
        pa_core::update::version::resolve_update_channel(version, preferred)
            .wire_name()
            .to_string()
    }

    fn telemetry_status(&self) -> String {
        pa_core::session_engine::telemetry::telemetry_status_text(&self.manager(), &self.agent_dir)
    }

    fn set_telemetry_enabled(&self, enabled: bool) -> Result<String> {
        pa_core::session_engine::telemetry::set_telemetry_enabled_text(
            &mut self.manager(),
            &self.agent_dir,
            enabled,
        )
    }

    fn telemetry_notice_due(&self) -> bool {
        // TS agent-session-services: telemetry enabled, onboarding
        // already shown (a first interactive launch belongs to the
        // onboarding screen; the notice surfaces on the next launch),
        // and the notice not yet shown.
        let manager = self.manager();
        pa_core::session_engine::telemetry::telemetry_switch(&manager).enabled()
            && manager.get_onboarding_shown()
            && !manager.get_telemetry_notice_shown()
    }

    fn set_telemetry_notice_shown(&self) -> Result<()> {
        self.manager().set_telemetry_notice_shown(true)
    }

    fn favorite_models(&self) -> Vec<String> {
        self.manager().get_favorite_models()
    }

    fn set_favorite_models(&self, models: &[String]) -> Result<()> {
        self.save(|manager| manager.set_favorite_models(models.to_vec()))
            .map(drop)
    }

    fn set_default_model(&self, provider: &str, model: &str) -> Result<()> {
        self.save(|manager| {
            manager.set_default_provider(provider.to_string())?;
            manager.set_default_model(model.to_string())
        })
        .map(drop)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The seam over the real pa-core settings store.
    #[test]
    fn seam_round_trips_through_the_settings_store() {
        let dir = tempfile::TempDir::new().expect("temp dir");
        let agent_dir = dir.path().join("agent");
        std::fs::create_dir_all(&agent_dir).expect("agent dir");
        let settings = CliClientSettings::new(dir.path().to_path_buf(), agent_dir.clone());

        assert!(settings.show_images());
        assert!(!settings.quiet_startup());
        assert_eq!(settings.idle_eviction_minutes(), "90");
        assert_eq!(settings.mermaid_rendering_mode(), "streaming");
        assert_eq!(settings.tree_filter_mode(), "user-only");
        assert!(settings.warnings_anthropic_extra_usage());

        settings.set_theme("dark").expect("theme");
        settings.set_idle_eviction_minutes("off").expect("idle");
        settings.set_tree_filter_mode("all").expect("tree filter");
        settings.set_show_images(false).expect("show images");

        assert_eq!(settings.theme().as_deref(), Some("dark"));
        assert_eq!(settings.idle_eviction_minutes(), "off");
        assert_eq!(settings.tree_filter_mode(), "all");
        assert!(!settings.show_images());

        let content =
            std::fs::read_to_string(agent_dir.join("settings.json")).expect("settings file");
        let value: serde_json::Value = serde_json::from_str(&content).expect("parse");
        assert_eq!(value["theme"], "dark");
        assert_eq!(value["idleEvictionMinutes"], "off");
        assert_eq!(value["treeFilterMode"], "all");

        // The turn-end signal defaults to off, persists under the terminal key, and refuses a
        // value the setting does not have.
        assert_eq!(settings.notify_on_turn_end(), "off");
        settings.set_notify_on_turn_end("bell").expect("signal");
        assert_eq!(settings.notify_on_turn_end(), "bell");
        assert!(settings.set_notify_on_turn_end("loud").is_err());
        let content =
            std::fs::read_to_string(agent_dir.join("settings.json")).expect("settings file");
        let value: serde_json::Value = serde_json::from_str(&content).expect("parse");
        assert_eq!(value["terminal"]["notifyOnTurnEnd"], "bell");

        // The compaction strategy, every-turn reflection and the shared prefix default to
        // summary, off and on, persist under the keys the session engine reads, and the strategy
        // refuses an unknown value.
        assert_eq!(
            (
                settings.compaction_strategy(),
                settings.auto_refine_every_turn(),
                settings.auto_refine_shared_prefix()
            ),
            ("summary".to_string(), false, true)
        );
        settings.set_compaction_strategy("stub").expect("strategy");
        settings
            .set_auto_refine_every_turn(true)
            .expect("every turn");
        settings
            .set_auto_refine_shared_prefix(false)
            .expect("shared prefix");
        assert!(settings.set_compaction_strategy("brief").is_err());
        let content =
            std::fs::read_to_string(agent_dir.join("settings.json")).expect("settings file");
        let value: serde_json::Value = serde_json::from_str(&content).expect("parse");
        assert_eq!(
            (
                settings.compaction_strategy(),
                settings.auto_refine_every_turn(),
                settings.auto_refine_shared_prefix(),
                value["compaction"]["strategy"].clone(),
                value["autoRefine"]["everyTurn"].clone(),
                value["autoRefine"]["sharedPrefix"].clone(),
            ),
            (
                "stub".to_string(),
                true,
                false,
                serde_json::json!("stub"),
                serde_json::json!(true),
                serde_json::json!(false)
            )
        );

        // The web search provider defaults to auto and persists the choice.
        assert_eq!(settings.web_search_provider(), "auto");
        settings.set_web_search_provider("eco").expect("provider");
        assert_eq!(settings.web_search_provider(), "eco");
        let content =
            std::fs::read_to_string(agent_dir.join("settings.json")).expect("settings file");
        let value: serde_json::Value = serde_json::from_str(&content).expect("parse");
        assert_eq!(value["webSearchProvider"], "eco");

        // The update channel starts unset (the version infers it) and
        // pins through the /nightly off path's seam.
        assert_eq!(settings.update_channel(), None);
        settings.set_update_channel("stable").expect("channel");
        assert_eq!(settings.update_channel().as_deref(), Some("stable"));
        let content =
            std::fs::read_to_string(agent_dir.join("settings.json")).expect("settings file");
        let value: serde_json::Value = serde_json::from_str(&content).expect("parse");
        assert_eq!(value["updateChannel"], "stable");
        // ...and the /nightly on path's.
        settings.set_update_channel("nightly").expect("channel");
        assert_eq!(settings.update_channel().as_deref(), Some("nightly"));

        // The factory's gate (`/factory on|off|status`): unset reads as
        // enabled (the default on), and the write persists the exact
        // nested-camelCase key the kernel's gate and the daemon's lane
        // advertisement read -- over the same document, leaving the other
        // keys alone.
        assert!(settings.factory_enabled());
        settings.set_factory_enabled(true).expect("factory enabled");
        assert!(settings.factory_enabled());
        let content =
            std::fs::read_to_string(agent_dir.join("settings.json")).expect("settings file");
        let value: serde_json::Value = serde_json::from_str(&content).expect("parse");
        assert_eq!(value["factory"]["enabled"], true);
        assert_eq!(value["theme"], "dark", "the write leaves the other keys");
        settings
            .set_factory_enabled(false)
            .expect("factory disabled");
        assert!(!settings.factory_enabled());
        let content =
            std::fs::read_to_string(agent_dir.join("settings.json")).expect("settings file");
        let value: serde_json::Value = serde_json::from_str(&content).expect("parse");
        assert_eq!(value["factory"]["enabled"], false);
    }

    /// The `/model` picker's favorites and default survive a restart: a fresh seam over the same
    /// directories (the next launch) reads back what the last one saved, and the default write
    /// leaves the recent list alone (setting a default is not a use).
    #[test]
    fn favorites_and_the_default_persist_across_a_restart() {
        let dir = tempfile::TempDir::new().expect("temp dir");
        let agent_dir = dir.path().join("agent");
        std::fs::create_dir_all(&agent_dir).expect("agent dir");
        let favorites = vec![
            "anthropic/claude-fable-5".to_string(),
            "openrouter/z-ai/glm-5.3".to_string(),
        ];
        {
            let settings = CliClientSettings::new(dir.path().to_path_buf(), agent_dir.clone());
            settings.set_favorite_models(&favorites).expect("favorites");
            settings
                .set_default_model("openrouter", "z-ai/glm-5.3")
                .expect("default");
        }
        let restarted = CliClientSettings::new(dir.path().to_path_buf(), agent_dir.clone());
        let manager = pa_core::settings::SettingsManager::create(dir.path(), &agent_dir);
        assert_eq!(
            (
                restarted.favorite_models(),
                manager.get_default_provider().map(str::to_string),
                manager.get_default_model().map(str::to_string),
                manager.get_recent_models(),
            ),
            (
                favorites,
                Some("openrouter".to_string()),
                Some("z-ai/glm-5.3".to_string()),
                Vec::new(),
            )
        );
    }

    /// A settings file that does not load refuses every save: the manager keeps the value in
    /// memory and returns `Ok`, so the seam must turn the recorded refusal into the error.
    #[test]
    fn a_refused_save_is_an_error_at_the_seam() {
        let dir = tempfile::TempDir::new().expect("temp dir");
        let agent_dir = dir.path().join("agent");
        std::fs::create_dir_all(&agent_dir).expect("agent dir");
        let malformed = "{\"theme\":\"dark\",}";
        std::fs::write(agent_dir.join("settings.json"), malformed).expect("settings file");
        let settings = CliClientSettings::new(dir.path().to_path_buf(), agent_dir.clone());

        let error = settings
            .set_show_images(false)
            .expect_err("the save is refused");
        assert!(error.to_string().contains("not saved"), "{error:#}");
        assert_eq!(
            std::fs::read_to_string(agent_dir.join("settings.json")).expect("settings file"),
            malformed
        );
    }

    /// The TUI picker cycles exactly the values pa-core parses (the TUI
    /// cannot link pa-core, so the composition root pins the two lists).
    #[test]
    fn the_settings_picker_offers_every_web_search_provider() {
        let parsed: Vec<&str> = pa_core::web_search::WebSearchProvider::all()
            .into_iter()
            .map(pa_core::web_search::WebSearchProvider::id)
            .collect();
        assert_eq!(
            pa_tui::settings_menu::WEB_SEARCH_PROVIDERS,
            parsed.as_slice()
        );
    }
}
