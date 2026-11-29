//! Headless e2e for the turn-end stats refresh: the refresh of the tray's context usage runs off
//! the run loop (AGENTS.md "Performance and the critical path"). The regression: the loop awaited
//! `get_session_stats` inline after the turn settled, so a daemon slow to answer it (a busy worker,
//! a wedged socket) held every key and every paint behind the 10 s request timeout.
#![cfg(unix)]

mod support;

use std::sync::mpsc;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use pa_tui::interactive::{HeadlessPlan, HeadlessStep, InteractiveOptions};
use serde_json::json;

use support::{
    accept_within_idle_window, attach_response, create_response, options, run_headless,
    serve_connection, session_stats_response, write_json, MockSupervisor,
};

/// How long the attached turn runs before `turn_end`/`agent_end` arrive.
const TURN_MS: u64 = 300;
/// Hang guard for the plan's condition waits only: far above any real wait. Neither bound times
/// the property; a loop that awaited the refresh inline fails on what the frames show, not on
/// a bound.
const HANG_GUARD_MS: u64 = 30_000;
/// The tray's context label once the refresh's reply lands (the attach snapshot has no usage).
const USAGE_LABEL: &str = "1.2k/200k";

#[test]
fn a_key_after_the_turn_paints_while_the_stats_request_hangs() {
    // The key's frame stamp goes to the mock, which answers `get_session_stats` only once it holds
    // it: the key paints while the daemon provably sits on the refresh, with no wall-clock race.
    // A loop that awaited the refresh inline could not stamp the key until its request gave up,
    // and then the late reply has no request to land on, so the usage never renders.
    let (stamp_tx, stamp_rx) = mpsc::channel();
    let stamp_rx = Arc::new(Mutex::new(Some(stamp_rx)));
    let held_reply = Arc::clone(&stamp_rx);
    let (released_tx, released_rx) = mpsc::channel();
    let plan = HeadlessPlan {
        steps: vec![
            // Released by the settled turn, in the loop iteration that spawned the refresh.
            HeadlessStep::WaitIdle {
                timeout_ms: HANG_GUARD_MS,
            },
            HeadlessStep::Type("q".to_string()),
            HeadlessStep::Timestamp(stamp_tx),
            HeadlessStep::WaitRender {
                needle: USAGE_LABEL.to_string(),
                timeout_ms: HANG_GUARD_MS,
            },
        ],
        width: 100,
        height: 30,
    };
    let outcome = run_headless(
        plan,
        |socket| InteractiveOptions {
            fullscreen_mouse: false,
            ..options(socket)
        },
        |socket| {
            let supervisor = MockSupervisor::bind(socket);
            move || {
                let Some(stream) = accept_within_idle_window(&supervisor.listener) else {
                    return;
                };
                serve_connection(stream, &[], |writer, request| {
                    match request.kind {
                        "create" => write_json(writer, &create_response(request.id)),
                        "attach" => {
                            let mut response = attach_response(request.id, "stats session");
                            response["data"]["snapshot"]["state"]["isStreaming"] = json!(true);
                            write_json(writer, &response);
                            let mut events = writer.try_clone().expect("clone event socket");
                            std::thread::spawn(move || {
                                std::thread::sleep(Duration::from_millis(TURN_MS));
                                for event_type in ["turn_end", "agent_end"] {
                                    write_json(
                                        &mut events,
                                        &json!({
                                            "type": "session_event",
                                            "activeSessionId": "s1",
                                            "event": { "type": event_type },
                                        }),
                                    );
                                }
                            });
                        }
                        // The turn-end refresh is answered only after the key painted; any later
                        // stats request (the exit's resume hint) is answered at once.
                        "get_session_stats" => {
                            let held = held_reply.lock().expect("stats hold").take();
                            let id = request.id.to_string();
                            let Some(stamp_rx) = held else {
                                write_json(writer, &session_stats_response(&id));
                                return true;
                            };
                            let mut late = writer.try_clone().expect("clone reply socket");
                            let released = released_tx.clone();
                            std::thread::spawn(move || {
                                // The sender is dropped when the plan ends, so this never hangs.
                                let Ok(stamp) = stamp_rx.recv() else {
                                    return;
                                };
                                write_json(&mut late, &session_stats_response(&id));
                                let _ = released.send(stamp);
                            });
                        }
                        _ => return false,
                    }
                    true
                });
            }
        },
    );
    assert!(
        stamp_rx.lock().expect("stats hold").is_none(),
        "the settled turn asked for the session stats"
    );
    released_rx
        .recv()
        .expect("the key's frame was stamped while the stats reply was held");
    let typed_at = outcome
        .frames
        .iter()
        .position(|frame| frame.lines().any(|line| line.contains('q')))
        .expect("the typed key reached a frame");
    assert!(
        !outcome.frames[typed_at].contains(USAGE_LABEL),
        "the key's frame painted before the refresh's reply landed"
    );
    assert!(
        outcome.frames.last().is_some_and(
            |frame| frame.contains(USAGE_LABEL) && frame.lines().any(|line| line.contains('q'))
        ),
        "the refresh's reply landed in the tray after the key, which stays typed"
    );
}
