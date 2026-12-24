//! Headless e2e for the run summary row's clock: the submit's ack starts the run's clock, and
//! the run's `agent_start`, however late it arrives, belongs to that run and does not restart
//! it, so `Worked for …` covers the time since the ack.
#![cfg(unix)]
#![warn(clippy::allow_attributes_without_reason)]

mod support;

use std::sync::mpsc;

use pa_tui::interactive::{HeadlessPlan, HeadlessStep};
use serde_json::json;

use support::{
    attach_response, create_response, detach_response, options, run_headless, serve_connection,
    session_stats_response, write_json, write_session_event, MockSupervisor, Request,
};

/// The loader second the run's `agent_start` waits for: the ack's clock has run this long.
const LATE_SECS: u64 = 2;

#[test]
fn a_late_agent_start_keeps_the_clock_the_ack_started() {
    let (marks_tx, marks) = mpsc::channel();
    let outcome = run_headless(
        HeadlessPlan {
            steps: vec![
                HeadlessStep::Submit("go".to_string()),
                // The ack's loader has counted to `LATE_SECS`: only then may the run start.
                HeadlessStep::WaitRender {
                    needle: format!("\u{b7} {LATE_SECS}s"),
                    timeout_ms: 30_000,
                },
                HeadlessStep::Timestamp(marks_tx),
                HeadlessStep::WaitRender {
                    needle: "Worked for".to_string(),
                    timeout_ms: 30_000,
                },
            ],
            width: 100,
            height: 30,
        },
        options,
        |socket| {
            let supervisor = MockSupervisor::bind(socket);
            move || {
                let (stream, _) = supervisor.listener.accept().expect("accept");
                serve_connection(stream, &[], |writer, Request { id, kind, .. }| {
                    match kind {
                        "create" => write_json(writer, &create_response(id)),
                        "attach" => write_json(writer, &attach_response(id, "clock session")),
                        "get_session_stats" => write_json(writer, &session_stats_response(id)),
                        "prompt" => {
                            write_json(
                                writer,
                                &json!({ "type": "response", "id": id, "command": "prompt",
                                         "success": true }),
                            );
                            // The run's frames arrive only after the ack's clock has run.
                            marks.recv().expect("the late-start mark");
                            for event in [
                                json!({ "type": "agent_start" }),
                                json!({ "type": "turn_start" }),
                                json!({ "type": "turn_end" }),
                                json!({ "type": "agent_end" }),
                            ] {
                                write_session_event(writer, &event);
                            }
                        }
                        "detach" => write_json(writer, &detach_response(id)),
                        _ => return false,
                    }
                    true
                });
            }
        },
    );
    let row = outcome
        .frames
        .iter()
        .rev()
        .find_map(|frame| frame.lines().find(|line| line.contains("Worked for")))
        .expect("the run's summary row")
        .trim()
        .to_string();
    // The summary reads the same clock the loader showed at `LATE_SECS`, later.
    let secs = row
        .strip_prefix("Worked for ")
        .and_then(|rest| rest.split_once("s \u{b7} "))
        .and_then(|(secs, _)| secs.parse::<u64>().ok())
        .expect("a whole-second elapsed time");
    assert_eq!(
        (
            secs >= LATE_SECS,
            row.replacen(&format!("{secs}s"), "Ns", 1)
        ),
        (
            true,
            "Worked for Ns \u{b7} 0 tool calls \u{b7} 0 tokens".to_string()
        ),
        "the row: {row}"
    );
}
