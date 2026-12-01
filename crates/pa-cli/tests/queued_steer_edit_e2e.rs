#![cfg_attr(
    unix,
    expect(
        clippy::large_futures,
        reason = "the headless `run_interactive` future stays on the stack; the test awaits one"
    )
)]

//! A steer the running turn already holds is shown in the pending strip but is not offered for
//! editing: an edit of it would be refused by the daemon (the turn reads the original), and the
//! edited text, kept in the editor, would then go out again as a new prompt.
#![cfg(unix)]

mod support;

use support::runtime_daemon::RuntimeDaemon;

use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use pa_tui::interactive::{
    run_interactive, HeadlessPlan, HeadlessStep, InteractiveOptions, ModelSelection,
    SessionSelection, UiMode,
};
use serde_json::json;

fn options(socket: &std::path::Path, dir: &std::path::Path) -> InteractiveOptions {
    InteractiveOptions {
        models: None,
        socket_path: socket.to_path_buf(),
        cwd: dir.to_path_buf(),
        session_dir: None,
        script_path: None,
        model_selection: ModelSelection::default(),
        model_catalog: Vec::new(),
        model_configured_providers: std::collections::HashSet::default(),
        model_recent_models: Vec::new(),
        default_thinking_level: None,
        no_session: false,
        session: SessionSelection::New,
        initial_message: None,
        show_images: true,
        fullscreen_mouse: true,
        theme: "prime".to_string(),
        code_block_indent: "  ".to_string(),
        tree_filter_mode: String::new(),
        branch_summary_skip_prompt: false,
        version: "0.0.0".to_string(),
        onboarding: None,
        telemetry_disabled: None,
        client_auth: None,
        traces: None,
        provider_auth: None,
        update_commands: None,
        telemetry: None,
        keybindings: pa_tui::keybindings::KeybindingsManager::new(),
        session_rlm_depth: None,
        prompt_stash: std::sync::Arc::default(),
        session_has_children: false,
        restore_dock_focus: false,
        client_settings: None,
    }
}

fn key(code: KeyCode, modifiers: KeyModifiers) -> HeadlessStep {
    HeadlessStep::Key(KeyEvent::new(code, modifiers))
}

fn wait_render(needle: &str) -> HeadlessStep {
    HeadlessStep::WaitRender {
        needle: needle.to_string(),
        timeout_ms: 10_000,
    }
}

/// The steer goes out while the first reply is held, so the turn takes it before its reply
/// begins and the strip lists it. The queue-edit key on it then must not open it for editing:
/// the typed text and Enter go out as a new steer of their own, the original steer reaches the
/// model once, and its edited copy never does.
#[tokio::test]
async fn a_steer_the_turn_holds_is_not_offered_for_editing() {
    let dir = tempfile::TempDir::new().expect("temp dir");
    let script = dir.path().join("script.json");
    std::fs::write(
        &script,
        json!({ "responses": [
            { "text": "first reply", "delayMs": 4_000 },
            "reply two",
            "reply three",
        ]})
        .to_string(),
    )
    .expect("write the script");
    let daemon = RuntimeDaemon::spawn_scripted(dir.path(), &script);
    let steps = vec![
        HeadlessStep::Type("first prompt".to_string()),
        key(KeyCode::Enter, KeyModifiers::NONE),
        wait_render("Waiting"),
        HeadlessStep::Type("steer X".to_string()),
        key(KeyCode::Enter, KeyModifiers::NONE),
        wait_render("Steering: steer X"),
        key(KeyCode::Up, KeyModifiers::ALT),
        HeadlessStep::Type(" edited".to_string()),
        key(KeyCode::Enter, KeyModifiers::NONE),
        HeadlessStep::WaitIdle { timeout_ms: 20_000 },
        key(KeyCode::Enter, KeyModifiers::NONE),
        HeadlessStep::WaitIdle { timeout_ms: 20_000 },
    ];
    let frames = run_interactive(
        options(&daemon.socket, dir.path()),
        UiMode::Headless(HeadlessPlan {
            steps,
            width: 110,
            height: 44,
        }),
    )
    .await
    .expect("interactive run")
    .frames;
    let last = frames.last().expect("frames rendered");
    assert!(
        frames.iter().all(|frame| !frame.contains("Queue changed"))
            && last.matches("steer X").count() == 1
            && !last.contains("steer X edited"),
        "the held steer reached the model once and no edit of it was sent:\n{last}"
    );
}
