#![cfg_attr(
    unix,
    expect(
        clippy::large_futures,
        reason = "the headless TUI run stays on the stack; the test awaits one at a time"
    )
)]

//! End-to-end verifier for the Esc Esc rewind undoing the agent's code: the
//! real runtime daemon runs a scripted turn whose cell edits a file and
//! creates another, then the TUI's double Escape opens the session tree, the
//! user picks the prompt and "Restore code and conversation", and the files
//! are back as they were before the turn (the new file gone), with the note
//! saying how many were restored.
#![cfg(unix)]

mod support;

use std::path::Path;

use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use pa_tui::interactive::{HeadlessPlan, HeadlessStep};
use support::runtime_daemon::RuntimeDaemon;

/// The runtime daemon for `dir` (agent dir `<dir>/agent`), its sessions'
/// turns answered by `script`, offline.
fn spawn_daemon(dir: &Path, script: &serde_json::Value) -> RuntimeDaemon {
    let script_path = dir.join("script.json");
    std::fs::write(&script_path, script.to_string()).expect("write script");
    RuntimeDaemon::spawn_with(dir, |command| {
        command
            .env("PI_OFFLINE", "1")
            .env("TMPDIR", dir)
            .env("PRIME_AGENT_FAUX_SCRIPT", &script_path)
            .env_remove("PRIME_TEAM_ID");
        for provider in pa_ai::models_generated::get_providers() {
            if let Some(vars) = pa_ai::env_api_keys::get_api_key_env_vars(provider) {
                for var in vars {
                    command.env_remove(var);
                }
            }
        }
    })
}

#[tokio::test]
async fn esc_esc_restores_the_code_a_turn_changed() {
    let dir = tempfile::TempDir::new().expect("temp dir");
    let session_dir = dir.path().join("agent").join("sessions");
    std::fs::create_dir_all(&session_dir).expect("session dir");
    // The project is a directory of its own: the daemon's temp dir (`TMPDIR`
    // is `dir`) is never a checkpointed workspace.
    let workspace = dir.path().join("project");
    std::fs::create_dir_all(&workspace).expect("workspace");
    std::fs::write(workspace.join("main.rs"), "fn main() {}\n").expect("write");
    let script = serde_json::json!({
        "engine": "faux",
        "responses": [
            { "content": [
                { "type": "text", "text": "Editing." },
                { "type": "toolCall", "name": "eval", "id": "toolu_cell01", "arguments": {
                    "code": "(bash \"echo 'fn main() { edited() }' > main.rs; echo new > added.rs\")"
                } },
            ] },
            "edited the code",
        ],
    });
    let daemon = spawn_daemon(dir.path(), &script);
    let options = pa_tui::interactive::InteractiveOptions {
        models: None,
        socket_path: daemon.socket.clone(),
        cwd: workspace.clone(),
        session_dir: Some(session_dir.clone()),
        script_path: Some(dir.path().join("script.json")),
        model_selection: pa_tui::interactive::ModelSelection::default(),
        model_catalog: Vec::new(),
        model_configured_providers: std::collections::HashSet::default(),
        model_recent_models: Vec::new(),
        default_thinking_level: None,
        no_session: false,
        session: pa_tui::interactive::SessionSelection::New,
        show_images: true,
        fullscreen_mouse: true,
        initial_message: None,
        theme: "prime".to_string(),
        code_block_indent: "  ".to_string(),
        tree_filter_mode: String::new(),
        // The rewind choice is the only question: no summary prompt after it.
        branch_summary_skip_prompt: true,
        version: "0.0.0".to_string(),
        onboarding: None,
        telemetry_disabled: None,
        client_auth: None,
        telemetry: None,
        keybindings: pa_tui::keybindings::KeybindingsManager::new(),
        session_rlm_depth: None,
        prompt_stash: std::sync::Arc::default(),
        session_has_children: false,
        restore_dock_focus: false,
        client_settings: None,
        provider_auth: None,
        traces: None,
        update_commands: None,
    };
    let key = |code: KeyCode| HeadlessStep::Key(KeyEvent::new(code, KeyModifiers::NONE));
    let wait = |needle: &str| HeadlessStep::WaitRender {
        needle: needle.to_string(),
        timeout_ms: 30_000,
    };
    let plan = HeadlessPlan {
        steps: vec![
            HeadlessStep::Submit("change the code".to_string()),
            wait("edited the code"),
            HeadlessStep::WaitIdle { timeout_ms: 60_000 },
            // Esc Esc on an idle session with an empty editor opens the tree.
            key(KeyCode::Esc),
            key(KeyCode::Esc),
            wait("Session tree"),
            // The search narrows the tree to the prompt, which Enter picks.
            HeadlessStep::Type("change the".to_string()),
            key(KeyCode::Enter),
            wait("Rewind to here?"),
            // The default row: code and conversation.
            key(KeyCode::Enter),
            wait("Restored 2 files"),
        ],
        width: 100,
        height: 40,
    };
    support::scrub_ambient_provider_credentials();
    let outcome = tokio::time::timeout(
        std::time::Duration::from_secs(300),
        pa_tui::interactive::run_interactive(options, pa_tui::interactive::UiMode::Headless(plan)),
    )
    .await
    .expect("the headless run settles")
    .expect("interactive run");
    let rendered = outcome.frames.join("\n");
    let read = |name: &str| std::fs::read_to_string(workspace.join(name)).ok();
    assert_eq!(
        (
            read("main.rs"),
            read("added.rs"),
            rendered.contains("Restore code and conversation"),
            rendered.contains("Restored 2 files"),
        ),
        (Some("fn main() {}\n".to_string()), None, true, true),
        "{rendered}"
    );
    drop(daemon);
}
