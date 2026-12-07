//! Headless e2e for the CLI reopen's first paint (latency study item R9, a divergence from
//! TS): `--resume`/`--attach` paints the chrome with a loading row where the transcript lands before
//! the attach answers, and keys typed during the open still apply after the attach lands.
#![cfg(unix)]

mod support;

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use pa_tui::interactive::{HeadlessPlan, HeadlessStep, InteractiveOptions, SessionSelection};
use serde_json::json;

use support::{
    accept_within_idle_window, attach_response, options, run_headless, serve_connection,
    write_json, MockSupervisor,
};

/// How long the mock daemon sits on the attach: a large session's restore.
const ATTACH_DELAY: Duration = Duration::from_millis(600);

#[test]
fn a_cli_reopen_paints_the_chrome_before_the_attach_answers() {
    let attach_answered_at: Arc<Mutex<Option<Instant>>> = Arc::default();
    let answered = Arc::clone(&attach_answered_at);
    let (stamp_tx, stamp_rx) = std::sync::mpsc::channel();
    let plan = HeadlessPlan {
        steps: vec![
            // Typed while the attach is still pending: queued, applied after the open.
            HeadlessStep::WaitMs(100),
            HeadlessStep::Type("hi".to_string()),
            HeadlessStep::WaitRender {
                needle: "settled answer".to_string(),
                timeout_ms: 5_000,
            },
            HeadlessStep::Timestamp(stamp_tx),
        ],
        width: 100,
        height: 30,
    };
    let outcome = run_headless(
        plan,
        |socket| InteractiveOptions {
            fullscreen_mouse: false,
            session: SessionSelection::Attach("s1".to_string()),
            ..options(socket)
        },
        |socket| {
            let supervisor = MockSupervisor::bind(socket);
            move || {
                let Some(stream) = accept_within_idle_window(&supervisor.listener) else {
                    return;
                };
                serve_connection(stream, &[], |writer, request| {
                    if request.kind != "attach" {
                        return false;
                    }
                    std::thread::sleep(ATTACH_DELAY);
                    let mut response = attach_response(request.id, "resumed session");
                    response["data"]["snapshot"]["messages"] = json!([
                        { "role": "user", "content": "the question", "timestamp": 0 },
                        {
                            "role": "assistant",
                            "content": [{ "type": "text", "text": "settled answer" }],
                            "timestamp": 0,
                        },
                    ]);
                    answered
                        .lock()
                        .expect("attach clock")
                        .get_or_insert(Instant::now());
                    write_json(writer, &response);
                    true
                });
            }
        },
    );
    let _ = stamp_rx.recv().expect("the content frame was stamped");
    assert!(
        attach_answered_at.lock().expect("attach clock").is_some(),
        "the attach was answered"
    );
    let first = outcome.frames.first().expect("a first frame");
    assert!(
        first.contains("Loading session") && !first.contains("settled answer"),
        "the first frame is the loading chrome, painted before the attach answered:\n{first}"
    );
    assert!(
        outcome
            .frames
            .iter()
            .all(|frame| !frame.contains("prime agent")),
        "a reopen never renders the brand splash:\n{}",
        outcome.frames.join("\n---frame---\n")
    );
    let last = outcome.frames.last().expect("a last frame");
    assert!(
        last.contains("settled answer") && !last.contains("Loading session"),
        "the attach replaced the loading row with the transcript:\n{last}"
    );
    assert!(
        last.lines().any(|line| line.contains("hi")),
        "the keys typed during the open applied after the attach:\n{last}"
    );
}

/// The last attach's tray values, as the composition root's settings seam hands them back.
struct Prepainted;

impl pa_tui::client_settings::ClientSettings for Prepainted {
    fn prepaint_chrome(&self) -> Option<pa_tui::client_settings::PrepaintChrome> {
        Some(pa_tui::client_settings::PrepaintChrome {
            model_id: Some("cached-model".to_string()),
            thinking_suffix: Some("high".to_string()),
            context_tokens: Some(1_200),
            context_window: Some(200_000),
            ..Default::default()
        })
    }
    fn compaction_threshold_percent(&self) -> f64 {
        95.0
    }
    fn set_compaction_threshold_percent(&self, _percent: f64) -> anyhow::Result<()> {
        Ok(())
    }
    fn theme(&self) -> Option<String> {
        None
    }
    fn set_theme(&self, _theme: &str) -> anyhow::Result<()> {
        Ok(())
    }
    fn image_model(&self) -> Option<String> {
        None
    }
    fn default_service_tier(&self) -> String {
        "default".to_string()
    }
    fn set_default_service_tier(&self, _tier: &str) -> anyhow::Result<()> {
        Ok(())
    }
    fn show_images(&self) -> bool {
        true
    }
    fn set_show_images(&self, _enabled: bool) -> anyhow::Result<()> {
        Ok(())
    }
    fn clear_on_shrink(&self) -> bool {
        false
    }
    fn set_clear_on_shrink(&self, _enabled: bool) -> anyhow::Result<()> {
        Ok(())
    }
    fn show_terminal_progress(&self) -> bool {
        false
    }
    fn set_show_terminal_progress(&self, _enabled: bool) -> anyhow::Result<()> {
        Ok(())
    }
    fn image_auto_resize(&self) -> bool {
        true
    }
    fn set_image_auto_resize(&self, _enabled: bool) -> anyhow::Result<()> {
        Ok(())
    }
    fn block_images(&self) -> bool {
        false
    }
    fn set_block_images(&self, _blocked: bool) -> anyhow::Result<()> {
        Ok(())
    }
    fn enable_skill_commands(&self) -> bool {
        true
    }
    fn set_enable_skill_commands(&self, _enabled: bool) -> anyhow::Result<()> {
        Ok(())
    }
    fn enable_builtin_skills(&self) -> bool {
        true
    }
    fn set_enable_builtin_skills(&self, _enabled: bool) -> anyhow::Result<()> {
        Ok(())
    }
    fn show_hardware_cursor(&self) -> bool {
        false
    }
    fn set_show_hardware_cursor(&self, _enabled: bool) -> anyhow::Result<()> {
        Ok(())
    }
    fn editor_padding_x(&self) -> u64 {
        0
    }
    fn set_editor_padding_x(&self, _padding: u64) -> anyhow::Result<()> {
        Ok(())
    }
    fn autocomplete_max_visible(&self) -> u64 {
        5
    }
    fn set_autocomplete_max_visible(&self, _max_visible: u64) -> anyhow::Result<()> {
        Ok(())
    }
    fn quiet_startup(&self) -> bool {
        false
    }
    fn set_quiet_startup(&self, _quiet: bool) -> anyhow::Result<()> {
        Ok(())
    }
    fn idle_eviction_minutes(&self) -> String {
        "90".to_string()
    }
    fn set_idle_eviction_minutes(&self, _value: &str) -> anyhow::Result<()> {
        Ok(())
    }
    fn mermaid_rendering_mode(&self) -> String {
        "streaming".to_string()
    }
    fn set_mermaid_rendering_mode(&self, _mode: &str) -> anyhow::Result<()> {
        Ok(())
    }
    fn tree_filter_mode(&self) -> String {
        "user-only".to_string()
    }
    fn set_tree_filter_mode(&self, _mode: &str) -> anyhow::Result<()> {
        Ok(())
    }
    fn chat_detail(&self) -> String {
        "overview".to_string()
    }
    fn set_chat_detail(&self, _detail: &str) -> anyhow::Result<()> {
        Ok(())
    }
    fn warnings_anthropic_extra_usage(&self) -> bool {
        true
    }
    fn set_warnings_anthropic_extra_usage(&self, _enabled: bool) -> anyhow::Result<()> {
        Ok(())
    }
    fn telemetry_status(&self) -> String {
        String::new()
    }
    fn set_telemetry_enabled(&self, _enabled: bool) -> anyhow::Result<String> {
        Ok(String::new())
    }
}

/// How long the hanging daemon holds its hello: far past any honest first frame.
const HELLO_DELAY: Duration = Duration::from_millis(1_500);

/// The first frame never waits on the daemon (AGENTS.md "Performance and the critical path"): a
/// daemon that accepts the connection and does not answer its hello still gets the loading chrome
/// painted at once, with the last attach's tray values, and the open lands once it answers,
/// dropping the values its attach does not report.
#[test]
fn a_daemon_that_does_not_answer_never_delays_the_first_frame() {
    let hello_at: Arc<Mutex<Option<Instant>>> = Arc::default();
    let greeted = Arc::clone(&hello_at);
    let (stamp_tx, stamp_rx) = std::sync::mpsc::channel();
    let plan = HeadlessPlan {
        steps: vec![
            HeadlessStep::Timestamp(stamp_tx),
            HeadlessStep::WaitRender {
                needle: "settled answer".to_string(),
                timeout_ms: 10_000,
            },
        ],
        width: 100,
        height: 30,
    };
    let outcome = run_headless(
        plan,
        |socket| InteractiveOptions {
            fullscreen_mouse: false,
            session: SessionSelection::Attach("s1".to_string()),
            client_settings: Some(Arc::new(Prepainted)),
            ..options(socket)
        },
        |socket| {
            let supervisor = MockSupervisor::bind(socket);
            move || {
                let Some(stream) = accept_within_idle_window(&supervisor.listener) else {
                    return;
                };
                std::thread::sleep(HELLO_DELAY);
                greeted
                    .lock()
                    .expect("hello clock")
                    .get_or_insert(Instant::now());
                serve_connection(stream, &[], |writer, request| {
                    if request.kind != "attach" {
                        return false;
                    }
                    let mut response = attach_response(request.id, "resumed session");
                    response["data"]["snapshot"]["messages"] = json!([{
                        "role": "assistant",
                        "content": [{ "type": "text", "text": "settled answer" }],
                        "timestamp": 0,
                    }]);
                    write_json(writer, &response);
                    true
                });
            }
        },
    );
    let (stamped_at, renders) = stamp_rx.recv().expect("the opening was stamped");
    let hello_at = hello_at
        .lock()
        .expect("hello clock")
        .expect("the daemon answered its hello");
    assert!(
        stamped_at < hello_at && renders == 1,
        "the loading frame painted before the daemon answered (stamped {:?} before the hello, \
         after {renders} render(s))",
        hello_at.checked_duration_since(stamped_at)
    );
    let first = outcome.frames.first().expect("a first frame");
    let last = outcome.frames.last().expect("a last frame");
    assert!(
        first.contains("Loading session")
            && first.contains("cached-model:high")
            && first.contains("~1.2k/200k")
            && last.contains("settled answer")
            && !last.contains("cached-model"),
        "the loading chrome painted first with the last attach's tray, and the attach replaced \
         both:\n{}",
        outcome.frames.join("\n---frame---\n")
    );
}
