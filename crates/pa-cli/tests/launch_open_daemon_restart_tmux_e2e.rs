#![cfg(unix)]

//! tmux user-level verifier for the launch's open riding out a daemon restart: the real
//! `prime-agent` binary runs in a private tmux server against its own daemon, an isolated HOME
//! and the scripted faux provider. The debug-only seam `PA_DAEMON_DIE_ON_ATTACH` ends the daemon
//! as the launch's attach of its new session arrives, before it is answered; the restart owner
//! starts the daemon again, and the launch retries its open against it: the chat answers a
//! prompt, and the daemon holds exactly one session (the retried create opened the session the
//! first one made, not a second).
//!
//! Every wait polls the captured pane (or a file) for observable state under a deadline;
//! nothing sleeps for a fixed time.

mod support;

use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::time::{Duration, Instant};

use serde_json::{json, Value};

const WAIT: Duration = Duration::from_secs(60);

/// What the pane prints when the product's process ends, so a wait fails at once with the
/// product's own error instead of waiting out its deadline.
const EXITED: &str = "product exited with status";

/// A private tmux server (its own socket in the test's temp dir) holding one pane that runs
/// the product; dropped, it shuts the product's daemon down and kills the server.
struct Pane {
    socket: PathBuf,
    launcher: PathBuf,
}

impl Pane {
    fn tmux(&self, args: &[&str]) -> Output {
        Command::new("tmux")
            .arg("-S")
            .arg(&self.socket)
            .args(args)
            .output()
            .expect("tmux runs (install tmux to run this verifier)")
    }

    fn screen(&self) -> String {
        String::from_utf8_lossy(&self.tmux(&["capture-pane", "-p", "-t", "main"]).stdout)
            .into_owned()
    }

    /// Poll the pane until `ready` holds; the screen it held then.
    fn wait(&self, what: &str, ready: impl Fn(&str) -> bool) -> String {
        let deadline = Instant::now() + WAIT;
        loop {
            let screen = self.screen();
            if ready(&screen) {
                return screen;
            }
            assert!(
                !screen.contains(EXITED),
                "the product exited while waiting for {what}; the screen:\n{screen}"
            );
            assert!(
                Instant::now() < deadline,
                "timed out waiting for {what}; the screen:\n{screen}"
            );
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    /// Run the product's `args` (a daemon command) beside the pane; its stdout as JSON.
    fn command_json(&self, args: &[&str]) -> Value {
        let output = Command::new("sh")
            .arg(&self.launcher)
            .args(args)
            .output()
            .expect("the product runs");
        assert!(
            output.status.success(),
            "{args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice(&output.stdout).expect("the command prints JSON")
    }
}

impl Drop for Pane {
    fn drop(&mut self) {
        // The product's daemon outlives its client: stop it through the product's own command.
        let _ = Command::new("sh")
            .arg(&self.launcher)
            .args(["shutdown", "--force"])
            .output();
        let _ = self.tmux(&["kill-server"]);
    }
}

/// Poll until `path` exists.
fn wait_for_file(what: &str, path: &Path) {
    let deadline = Instant::now() + WAIT;
    while !path.exists() {
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(20));
    }
}

/// Start the product in a pane whose daemon dies at the first attach (`marker` is created as it
/// does).
fn start(dir: &Path, marker: &Path) -> Pane {
    let home = dir.join("home");
    let agent = home.join(".prime/agent");
    let project = dir.join("restart-chat");
    std::fs::create_dir_all(&agent).expect("agent dir");
    std::fs::create_dir_all(&project).expect("project dir");
    std::fs::write(
        agent.join("settings.json"),
        json!({ "onboardingCompleted": true, "onboardingShown": true,
                "telemetry": { "noticeShown": true } })
        .to_string(),
    )
    .expect("settings");
    let script = dir.join("faux.json");
    std::fs::write(
        &script,
        json!({ "engine": "faux", "responses": [{ "text": "survived answer" }] }).to_string(),
    )
    .expect("faux script");
    // The pane's whole environment, so nothing ambient (provider keys, the user's HOME, a
    // daemon socket) reaches the product.
    let launcher = dir.join("launch.sh");
    let quote = |path: &Path| format!("'{}'", path.display());
    std::fs::write(
        &launcher,
        format!(
            "cd {project}\nexec env -i PATH=/usr/bin:/bin HOME={home} TERM=xterm-256color \
             LANG=C.UTF-8 DO_NOT_TRACK=1 PI_OFFLINE=1 PRIME_AGENT_FAUX_SCRIPT={script} \
             PA_DAEMON_DIE_ON_ATTACH={marker} PRIME_AGENT_DAEMON_SOCKET={socket} {binary} \"$@\"\n",
            project = quote(&project),
            home = quote(&home),
            script = quote(&script),
            marker = quote(marker),
            socket = quote(&dir.join("daemon.sock")),
            binary = quote(Path::new(env!("CARGO_BIN_EXE_prime-agent"))),
        ),
    )
    .expect("launcher");
    let pane = Pane {
        socket: dir.join("tmux.sock"),
        launcher,
    };
    // The pane outlives the product, showing how it ended.
    let command = format!(
        "sh {}; echo \"{EXITED} $?\"; exec sleep 3600",
        quote(&pane.launcher)
    );
    let started = pane.tmux(&[
        "-f",
        "/dev/null",
        "new-session",
        "-d",
        "-s",
        "main",
        "-x",
        "100",
        "-y",
        "30",
        &command,
    ]);
    assert!(
        started.status.success(),
        "tmux new-session: {}",
        String::from_utf8_lossy(&started.stderr)
    );
    pane
}

/// The session ids a `list` reply names.
fn session_ids(list: &Value) -> Vec<String> {
    let mut ids: Vec<String> = list["sessions"]
        .as_array()
        .expect("the list's sessions")
        .iter()
        .map(|row| {
            row["sessionId"]
                .as_str()
                .or_else(|| row["id"].as_str())
                .expect("a session row's id")
                .to_string()
        })
        .collect();
    ids.sort();
    ids.dedup();
    ids
}

#[test]
fn the_launch_open_rides_out_a_daemon_that_dies_under_its_attach() {
    let dir = tempfile::TempDir::new_in(
        pa_types::platform::canonicalize(std::env::temp_dir()).expect("temp root"),
    )
    .expect("temp dir");
    let marker = dir.path().join("died-on-attach");
    let pane = start(dir.path(), &marker);
    // The daemon died as the launch's attach arrived.
    wait_for_file("the daemon to die under the attach", &marker);
    pane.wait("the composer", |screen| screen.contains("faux"));
    assert!(pane
        .tmux(&["send-keys", "-t", "main", "-l", "hello"])
        .status
        .success());
    assert!(pane
        .tmux(&["send-keys", "-t", "main", "Enter"])
        .status
        .success());
    pane.wait("the answer", |screen| screen.contains("survived answer"));
    // One session, open in the restarted daemon: the retried create opened the first one.
    let open = session_ids(&pane.command_json(&["list", "--json"]));
    let saved = session_ids(&pane.command_json(&["list", "--all", "--json"]));
    assert_eq!(open.len(), 1, "the open sessions: {open:?}");
    assert_eq!(saved, open, "every session the daemon keeps");
}
