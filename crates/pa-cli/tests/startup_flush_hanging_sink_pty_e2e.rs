//! Real-pty e2e for AGENTS.md "Performance and the critical path": the interactive launch,
//! entered where the shipped binary enters it (`pa_cli::main_with_runtime`), paints its first
//! frame while the startup telemetry's delivery hangs.
//!
//! The hanging sink is the launch's own: the local JSONL mirror the product telemetry client
//! writes (`<agent dir>/telemetry.jsonl`) is a FIFO nobody reads, so the delivery's open of it
//! blocks until this test opens the read end. A launch that awaits the startup flush anywhere
//! before its first frame never paints; the frame painting first is the property, and the
//! startup event arriving only once the test reads is the proof the delivery was held.
//! `interactive_mode::tests::the_startup_flush_never_blocks_the_first_frame` pins the hand-off
//! helper itself; this pins every await of the launch path around it.

#![cfg(unix)]

#[path = "support/mock_runtime.rs"]
mod mock_runtime;

use std::io::Read;
use std::os::fd::{AsRawFd, OwnedFd};
use std::os::unix::fs::OpenOptionsExt as _;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use nix::fcntl::{fcntl, FcntlArg::F_SETFL, OFlag};
use nix::pty::{openpty, Winsize};
use serde_json::{json, Value};

use mock_runtime::MockRuntime;

/// The child-mode config: set only when this very binary is re-executed as the launch under test.
const CHILD_ENV: &str = "PA_STARTUP_FLUSH_CHILD";

/// A hang guard, never a measure: a starved machine may take long to paint, and the held
/// delivery stays held for as long as this test does not read.
const HANG_GUARD: Duration = Duration::from_secs(60);

/// The alternate screen's entry, then the end of a synchronized update: the first frame painted.
const ALT_SCREEN_ENTER: &[u8] = b"\x1b[?1049h";
const PAINT_DONE: &[u8] = b"\x1b[?2026l";

/// The launch half: the shipped binary's entry point over the pty the parent opened, against the
/// parent's mock runtime daemon. A plain `cargo test` run passes trivially.
#[test]
fn startup_flush_child_mode() {
    let Ok(config) = std::env::var(CHILD_ENV) else {
        return;
    };
    let config: Value = serde_json::from_str(&config).expect("child config");
    std::env::set_current_dir(config["cwd"].as_str().expect("cwd")).expect("child cwd");
    let args = vec![
        "--daemon-socket".to_string(),
        config["socket"].as_str().expect("socket").to_string(),
    ];
    let _ = pa_cli::main_with_runtime(&args, &pa_cli::PrintRuntime);
}

#[test]
fn a_hanging_startup_sink_never_blocks_the_launchs_first_frame() {
    let dir = tempfile::TempDir::new().expect("temp dir");
    let root = pa_types::platform::canonicalize(dir.path()).expect("canonical temp dir");
    let agent_dir = root.join("agent");
    let cwd = root.join("project");
    std::fs::create_dir_all(&agent_dir).expect("agent dir");
    std::fs::create_dir_all(&cwd).expect("project dir");
    // A completed first run, so the launch opens the chat rather than the welcome.
    pa_core::settings::SettingsManager::create(&cwd, &agent_dir)
        .set_onboarding_shown(true)
        .expect("onboarding flag");
    let mirror = agent_dir.join("telemetry.jsonl");
    nix::unistd::mkfifo(&mirror, nix::sys::stat::Mode::S_IRWXU).expect("fifo mirror");

    // The runtime daemon the launch ensures and attaches to: `daemon2.sock` beside the socket the
    // launch is given.
    let daemon_socket = root.join("daemon.sock");
    let mock = MockRuntime::bind(&pa_runtime::daemon::socket_path(&daemon_socket));
    std::thread::spawn(move || {
        mock.serve_all(mock_runtime::session(mock_runtime::attached(
            "probe",
            None,
            &[],
        )));
    });

    let pty = openpty(
        Some(&Winsize {
            ws_row: 24,
            ws_col: 80,
            ws_xpixel: 0,
            ws_ypixel: 0,
        }),
        None,
    )
    .expect("open pty");
    let stdio = || -> Stdio { pty.slave.try_clone().expect("clone pty slave").into() };
    let child = Command::new(std::env::current_exe().expect("test binary"))
        .arg("--exact")
        .arg("startup_flush_child_mode")
        .env(
            CHILD_ENV,
            json!({
                "socket": daemon_socket.display().to_string(),
                "cwd": cwd.display().to_string(),
            })
            .to_string(),
        )
        .env("HOME", &root)
        .env("PRIME_AGENT_CODING_AGENT_DIR", &agent_dir)
        // Telemetry on, as a user's launch has it: the repo's cargo env opts every test out, and
        // offline mode turns it off.
        .env_remove("PI_OFFLINE")
        .env_remove("DO_NOT_TRACK")
        .env_remove("PRIME_AGENT_TELEMETRY")
        .env_remove("TMUX")
        .env_remove("RLM_DEPTH")
        .stdin(stdio())
        .stdout(stdio())
        .stderr(stdio())
        .spawn()
        .expect("spawn the launch child");
    let mut launch = Launch {
        child,
        master: PtyReader::new(pty.master),
    };

    // The first frame paints while nothing reads the mirror: no delivery can have completed.
    launch
        .master
        .wait_for(ALT_SCREEN_ENTER, 0, "the alternate screen");
    let entered =
        find_subsequence(&launch.master.output, ALT_SCREEN_ENTER).expect("the alternate screen");
    launch.master.wait_for(
        PAINT_DONE,
        entered,
        "the first frame, painted while the startup sink hangs",
    );

    // Only now does the mirror get a reader: the held delivery goes on and lands the launch's
    // `startup` event, which proves it was waiting at the sink while the frame painted.
    let mut reader = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(nix::libc::O_NONBLOCK)
        .open(&mirror)
        .expect("the mirror's read end");
    let deadline = Instant::now() + HANG_GUARD;
    let mut delivered = Vec::new();
    loop {
        let mut buffer = [0u8; 8192];
        match reader.read(&mut buffer) {
            Ok(n) => delivered.extend_from_slice(&buffer[..n]),
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {}
            Err(error) => panic!("reading the mirror: {error}"),
        }
        if String::from_utf8_lossy(&delivered)
            .lines()
            .filter_map(|line| serde_json::from_str::<Value>(line).ok())
            .any(|event| event["name"] == "startup")
        {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "the held startup delivery never landed once the mirror was read: {:?}",
            String::from_utf8_lossy(&delivered)
        );
        std::thread::sleep(Duration::from_millis(20));
    }
}

/// The launch child and its pty, killed and reaped on every exit path.
struct Launch {
    child: Child,
    master: PtyReader,
}

impl Drop for Launch {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// Non-blocking reader over the pty master, collecting the raw byte stream the launch writes.
struct PtyReader {
    file: std::fs::File,
    output: Vec<u8>,
}

impl PtyReader {
    fn new(master: OwnedFd) -> PtyReader {
        let fd = master.as_raw_fd();
        fcntl(fd, F_SETFL(OFlag::O_NONBLOCK)).expect("pty master non-blocking");
        PtyReader {
            file: master.into(),
            output: Vec::new(),
        }
    }

    /// Drain the master until `needle` appears at or after byte `from`, bounded by the hang guard.
    fn wait_for(&mut self, needle: &[u8], from: usize, what: &str) {
        let deadline = Instant::now() + HANG_GUARD;
        loop {
            if self
                .output
                .get(from..)
                .is_some_and(|tail| find_subsequence(tail, needle).is_some())
            {
                return;
            }
            let mut buffer = [0u8; 8192];
            match self.file.read(&mut buffer) {
                Ok(0) | Err(_) => {}
                Ok(n) => self.output.extend_from_slice(&buffer[..n]),
            }
            if Instant::now() > deadline {
                let text = String::from_utf8_lossy(&self.output);
                panic!(
                    "timeout waiting for {what}; pty tail:\n{}",
                    &text[text.len().saturating_sub(4000)..]
                );
            }
            std::thread::sleep(Duration::from_millis(20));
        }
    }
}

fn find_subsequence(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || haystack.len() < needle.len() {
        return None;
    }
    haystack
        .windows(needle.len())
        .position(|window| window == needle)
}
