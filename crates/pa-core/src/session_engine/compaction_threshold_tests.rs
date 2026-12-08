use super::*;

#[test]
fn default_percentage_preserves_the_current_threshold_and_strict_boundary() {
    let settings = CompactionSettings::default();
    for (window, output, expected) in [
        (1_048_576, 32_000, 996_147),
        (131_072, 32_768, 81_920),
        (128_000, 0, 111_616),
        (0, 0, 0),
    ] {
        assert_eq!(compaction_threshold(window, output, &settings), expected);
        assert!(!should_compact(expected, window, output, &settings));
        assert_eq!(
            should_compact(expected + 1, window, output, &settings),
            expected > 0
        );
    }
}

#[test]
fn custom_percentages_obey_both_ceilings_as_model_limits_change() {
    for (percent, expected_by_model) in [
        // The floor: 20,000 kept + 2 * 16,384 reserved + the carried user
        // messages (a tenth of the window, at most 20,000) + the re-read
        // files (4 * a fortieth of the window, at most 4 * 5,000) + 1.
        (1.0, [92_769, 78_980, 17_152]),
        (50.0, [524_288, 78_980, 17_152]),
        (62.5, [655_360, 81_920, 17_152]),
        (80.0, [838_860, 81_920, 17_152]),
        (95.0, [996_147, 81_920, 17_152]),
        (100.0, [1_000_192, 81_920, 17_152]),
    ] {
        let settings = CompactionSettings {
            threshold_percent: percent,
            ..Default::default()
        };
        for ((window, output), expected) in
            [(1_048_576, 32_000), (131_072, 32_768), (65_536, 32_000)]
                .into_iter()
                .zip(expected_by_model)
        {
            assert_eq!(compaction_threshold(window, output, &settings), expected);
            assert!(!should_compact(expected, window, output, &settings));
            assert!(should_compact(expected + 1, window, output, &settings));
        }
    }
}

#[test]
fn invalid_runtime_percentages_fall_back_without_losing_headroom() {
    for percent in [
        0.0,
        -1.0,
        100.01,
        f64::NAN,
        f64::INFINITY,
        f64::NEG_INFINITY,
    ] {
        let settings = CompactionSettings {
            threshold_percent: percent,
            ..Default::default()
        };
        assert_eq!(compaction_threshold(1_048_576, 32_000, &settings), 996_147);
        assert_eq!(compaction_threshold(131_072, 32_768, &settings), 81_920);
    }
    let settings = CompactionSettings {
        threshold_percent: 100.0,
        reserve_tokens: 1,
        ..Default::default()
    };
    assert_eq!(compaction_threshold(131_072, 32_768, &settings), 94_208);
    assert_eq!(compaction_threshold(4_000, 32_000, &settings), 0);
}

#[tokio::test]
async fn saved_percentage_applies_to_existing_sessions_without_changing_manual_budgets() {
    let dir = tempfile::tempdir().unwrap();
    let agent_dir = dir.path().join("agent");
    let agent = std::sync::Arc::new(pa_agent::agent::Agent::new(
        pa_agent::agent::AgentOptions::default(),
    ));
    let mut session = super::super::AgentSession::new(
        agent,
        crate::session::manager::SessionManager::in_memory(dir.path()),
        Vec::new(),
    )
    .await
    .unwrap();
    session.set_compaction_settings(CompactionSettings {
        reserve_tokens: 12_345,
        keep_recent_tokens: 567,
        ..Default::default()
    });
    session.set_auxiliary_model_context(super::super::auxiliary_model::AuxiliaryModelContext {
        cwd: dir.path().to_path_buf(),
        agent_dir: agent_dir.clone(),
    });
    let mut settings = crate::settings::SettingsManager::create(dir.path(), &agent_dir);
    assert_eq!(session.compaction_settings().threshold_percent, 95.0);
    settings.set_compaction_threshold_percent(80.5).unwrap();
    assert_eq!(
        session.compaction_settings(),
        CompactionSettings {
            threshold_percent: 80.5,
            reserve_tokens: 12_345,
            keep_recent_tokens: 567,
            ..Default::default()
        }
    );
    session.set_auto_compaction_enabled(false);
    assert!(!should_compact(
        1_000_000,
        1_048_576,
        32_000,
        &session.compaction_settings()
    ));
}

#[test]
fn low_percentages_leave_room_for_what_a_compaction_retains_and_both_summaries() {
    for percent in [1.0, 5.0, 10.0] {
        let settings = CompactionSettings {
            threshold_percent: percent,
            ..Default::default()
        };
        assert_eq!(compaction_threshold(128_000, 16_384, &settings), 78_369);
        assert!(!should_compact(78_369, 128_000, 16_384, &settings));
        assert!(should_compact(78_370, 128_000, 16_384, &settings));
        // The hard combined model ceiling wins even if retention cannot fit.
        assert_eq!(compaction_threshold(65_536, 32_000, &settings), 17_152);
    }
}

#[test]
fn background_compaction_is_due_between_the_soft_and_the_effective_threshold() {
    let context = |total_tokens: u64| {
        let mut reply = pa_ai::faux::faux_assistant_text_message(
            "reply",
            pa_ai::faux::FauxAssistantMessageOptions::default(),
        );
        reply.usage.total_tokens = total_tokens;
        vec![AgentMessage::Assistant(reply)]
    };
    let background = CompactionSettings {
        background_percent: Some(80.0),
        native: true,
        ..Default::default()
    };
    let stub = CompactionSettings {
        strategy: CompactionStrategy::Stub,
        ..background
    };
    // The effective threshold is 111,616 (128,000 window, no output budget); 80% of it is 89,292.
    for (tokens, settings, due) in [
        (89_292, background, false),
        (89_293, background, true),
        (111_616, background, true),
        (111_617, background, false),
        (100_000, CompactionSettings::default(), false),
        (100_000, stub, false),
    ] {
        assert_eq!(
            background_compaction_due(&context(tokens), 128_000, 0, &settings, ImageCosting::Flat),
            due,
            "{tokens} tokens under {settings:?}"
        );
    }
}
