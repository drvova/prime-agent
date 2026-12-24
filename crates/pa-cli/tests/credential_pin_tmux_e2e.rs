#![cfg(unix)]

//! tmux user-level verifier for the session credential pin: the real `prime-agent` binary runs
//! in a private tmux server against its own daemon and an isolated HOME holding two faux keys
//! for one provider: `key-default` in the default slot (`auth.json`) and `key-work` stored as the
//! named credential `work` (`auth-accounts.json`). Started with `--credential work`, the session
//! answers through a loopback chat-completions endpoint that records every request's bearer: each
//! one carries the pinned key, never the default slot's. The model picker names the account.
//!
//! A second check starts the product with `--profile work`, whose profile maps the provider to
//! that named credential: the new session sends only `key-work`, and the top bar tags the profile.
//!
//! A third check runs print mode (`-p`) with `--credential work`: the in-process run sends
//! only `key-work` too.
//!
//! Every wait polls the captured pane (or the recorded requests) for observable state under a
//! deadline; nothing sleeps for a fixed time.

mod support;

use std::fmt::Write as _;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde_json::json;

const WAIT: Duration = Duration::from_secs(60);

/// A private tmux server (its own socket in the test's temp dir) holding one pane that runs
/// the product; dropped, it shuts the product's daemon down and kills the server. The pane
/// stays after the product exits (`remain-on-exit`), so a launch that fails is told apart from
/// one that hangs before its first frame.
struct Pane {
    /// The test's temp dir: the isolated HOME, the daemon socket and the launcher live there.
    dir: PathBuf,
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

    /// Type `text` literally, then press Enter.
    fn submit(&self, text: &str) {
        assert!(self
            .tmux(&["send-keys", "-t", "main", "-l", text])
            .status
            .success());
        assert!(self
            .tmux(&["send-keys", "-t", "main", "Enter"])
            .status
            .success());
    }

    fn screen(&self) -> String {
        String::from_utf8_lossy(&self.tmux(&["capture-pane", "-p", "-t", "main"]).stdout)
            .into_owned()
    }

    /// Whether the product in the pane has exited (the pane is kept, dead, by `remain-on-exit`).
    fn dead(&self) -> bool {
        let listed = self.tmux(&["list-panes", "-t", "main", "-F", "#{pane_dead}"]);
        String::from_utf8_lossy(&listed.stdout).trim() == "1"
    }

    /// Poll the pane until `ready` holds; the screen it held then. A product that exits first,
    /// or a deadline that passes, fails with [`Pane::diagnostics`].
    fn wait(&self, what: &str, ready: impl Fn(&str) -> bool) -> String {
        let deadline = Instant::now() + WAIT;
        loop {
            let screen = self.screen();
            if ready(&screen) {
                return screen;
            }
            let dead = self.dead();
            if dead || Instant::now() >= deadline {
                let outcome = if dead {
                    "the product exited"
                } else {
                    "timed out"
                };
                panic!(
                    "{outcome} waiting for {what}; the screen:\n{screen}\n{}",
                    self.diagnostics()
                );
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    /// What tells a launch that exited from one that hangs before its first frame: the pane's
    /// state and whole history, the product's processes (the client, and the daemon with its
    /// restart owner) with each thread's state, the sockets present, and the daemon's logs, crash
    /// log and restart records from the isolated agent dir.
    #[expect(
        clippy::too_many_lines,
        reason = "one report, its sections in the order a reader checks them"
    )]
    fn diagnostics(&self) -> String {
        let mut report = String::new();
        let mut section = |title: &str, body: &str| {
            let _ = writeln!(report, "--- {title} ---\n{body}");
        };
        let tmux_text = |output: Output| {
            format!(
                "{}{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            )
        };
        section(
            "pane (dead, exit status, signal, pid, command, alternate screen)",
            &tmux_text(self.tmux(&[
                "list-panes",
                "-t",
                "main",
                "-F",
                "#{pane_dead} #{pane_dead_status} #{pane_dead_signal} #{pane_pid} \
                 #{pane_current_command} #{alternate_on}",
            ])),
        );
        section(
            "pane history",
            &tmux_text(self.tmux(&["capture-pane", "-p", "-t", "main", "-S", "-", "-E", "-"])),
        );
        // The product's processes: the pane's (its pid runs the client once the launcher's
        // `exec` lands) and every one whose command line names this test's dir (the daemon and
        // its restart owner are started with `--daemon-socket <dir>/daemon.sock`).
        let pane_pid = String::from_utf8_lossy(
            &self
                .tmux(&["list-panes", "-t", "main", "-F", "#{pane_pid}"])
                .stdout,
        )
        .trim()
        .to_string();
        let dir = self.dir.display().to_string();
        let ps = Command::new("ps")
            .args(["-eo", "pid,ppid,stat,etime,wchan:24,args"])
            .output()
            .map_or_else(
                |error| format!("ps: {error}"),
                |output| String::from_utf8_lossy(&output.stdout).into_owned(),
            );
        let mut pids = Vec::new();
        let mut rows = String::new();
        for line in ps.lines() {
            let pid = line.split_whitespace().next().unwrap_or_default();
            if line.contains(&dir) || (!pane_pid.is_empty() && pid == pane_pid) {
                pids.push(pid.to_string());
                rows.push_str(line);
                rows.push('\n');
            }
        }
        section("the product's processes", &rows);
        for pid in &pids {
            let mut threads = String::new();
            for task in std::fs::read_dir(format!("/proc/{pid}/task"))
                .into_iter()
                .flatten()
                .flatten()
            {
                let path = task.path();
                let read = |name: &str| {
                    std::fs::read_to_string(path.join(name))
                        .unwrap_or_default()
                        .trim()
                        .to_string()
                };
                // The state is the field after the parenthesized command in `stat`.
                let stat = read("stat");
                let state = stat
                    .rsplit_once(") ")
                    .and_then(|(_, rest)| rest.split_whitespace().next())
                    .unwrap_or_default()
                    .to_string();
                let _ = writeln!(
                    threads,
                    "{} {} {state} {}",
                    task.file_name().to_string_lossy(),
                    read("comm"),
                    read("wchan")
                );
            }
            section(
                &format!("threads of {pid} (tid, name, state, wchan)"),
                &threads,
            );
        }
        let sockets = ["daemon.sock", "daemon2.sock"]
            .iter()
            .map(|name| format!("{name}: {}", self.dir.join(name).exists()))
            .collect::<Vec<_>>()
            .join("\n");
        section("sockets present", &sockets);
        // The daemon's own log, its crash log and its restart owner's records under the isolated
        // agent dir: each file's last lines.
        let agent = self.dir.join("home/.prime/agent");
        let mut files: Vec<PathBuf> = ["logs", "runtime-daemon"]
            .iter()
            .flat_map(|sub| std::fs::read_dir(agent.join(sub)).into_iter().flatten())
            .flatten()
            .map(|entry| entry.path())
            .collect();
        for owner in std::fs::read_dir(agent.join("daemon-workers"))
            .into_iter()
            .flatten()
            .flatten()
        {
            files.extend(
                std::fs::read_dir(owner.path())
                    .into_iter()
                    .flatten()
                    .flatten()
                    .map(|entry| entry.path()),
            );
        }
        files.sort();
        for file in files.iter().filter(|file| file.is_file()) {
            let text = std::fs::read(file).map_or_else(
                |error| format!("unreadable: {error}"),
                |bytes| String::from_utf8_lossy(&bytes).into_owned(),
            );
            let lines: Vec<&str> = text.lines().collect();
            section(
                &file.display().to_string(),
                &lines[lines.len().saturating_sub(80)..].join("\n"),
            );
        }
        report
    }
}

impl Drop for Pane {
    fn drop(&mut self) {
        // The product's daemon outlives its client: stop it through the product's own command,
        // which stops either daemon.
        let _ = Command::new("sh")
            .arg(&self.launcher)
            .args(["shutdown", "--force"])
            .output();
        let _ = self.tmux(&["kill-server"]);
    }
}

/// A loopback chat-completions endpoint: every POST is answered with one streamed
/// `pinned answer`, and its `Authorization` header is recorded. Runs until the process ends.
fn completions_fixture() -> (String, Arc<Mutex<Vec<String>>>) {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind the fixture");
    let origin = format!("http://{}", listener.local_addr().expect("fixture address"));
    let bearers = Arc::new(Mutex::new(Vec::new()));
    let recorded = Arc::clone(&bearers);
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let recorded = Arc::clone(&recorded);
            std::thread::spawn(move || {
                let mut request = Vec::new();
                let mut chunk = [0u8; 8192];
                // The head, then the body its Content-Length announces.
                let head_end = loop {
                    let Ok(read) = stream.read(&mut chunk) else {
                        return;
                    };
                    if read == 0 {
                        return;
                    }
                    request.extend_from_slice(&chunk[..read]);
                    if let Some(end) = request.windows(4).position(|window| window == b"\r\n\r\n") {
                        break end + 4;
                    }
                };
                let head = String::from_utf8_lossy(&request[..head_end]).into_owned();
                let header = |name: &str| {
                    head.lines().find_map(|line| {
                        let (key, value) = line.split_once(':')?;
                        key.trim()
                            .eq_ignore_ascii_case(name)
                            .then(|| value.trim().to_string())
                    })
                };
                let length: usize = header("content-length")
                    .and_then(|value| value.parse().ok())
                    .unwrap_or(0);
                while request.len() < head_end + length {
                    let Ok(read) = stream.read(&mut chunk) else {
                        return;
                    };
                    if read == 0 {
                        break;
                    }
                    request.extend_from_slice(&chunk[..read]);
                }
                if !head.starts_with("POST ") {
                    let _ = stream.write_all(
                        b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                    );
                    return;
                }
                recorded
                    .lock()
                    .unwrap()
                    .push(header("authorization").unwrap_or_default());
                let chunk = |delta: serde_json::Value, finish: serde_json::Value| {
                    json!({ "id": "e2e", "object": "chat.completion.chunk", "created": 0,
                            "model": "e2e-model",
                            "choices": [{ "index": 0, "delta": delta, "finish_reason": finish }] })
                };
                let mut done = chunk(json!({}), json!("stop"));
                done["usage"] =
                    json!({ "prompt_tokens": 1, "completion_tokens": 2, "total_tokens": 3 });
                let body = format!(
                    "data: {}\n\ndata: {done}\n\ndata: [DONE]\n\n",
                    chunk(
                        json!({ "role": "assistant", "content": "pinned answer" }),
                        serde_json::Value::Null
                    )
                );
                let _ = write!(
                    stream,
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\n\
                     Connection: close\r\n\r\n{body}",
                    body.len()
                );
            });
        }
    });
    (origin, bearers)
}

/// Seed an isolated HOME whose agent dir holds both faux keys, and write the launcher that runs
/// the product inside it; the launcher's path.
fn seed(dir: &Path, origin: &str) -> PathBuf {
    let home = dir.join("home");
    let agent = home.join(".prime/agent");
    let project = dir.join("pin-chat");
    std::fs::create_dir_all(&agent).expect("agent dir");
    std::fs::create_dir_all(&project).expect("project dir");
    std::fs::write(
        agent.join("settings.json"),
        json!({ "onboardingCompleted": true, "onboardingShown": true,
                "telemetry": { "noticeShown": true },
                "defaultProvider": "openai", "defaultModel": "e2e-model" })
        .to_string(),
    )
    .expect("settings");
    std::fs::write(
        agent.join("models.json"),
        json!({ "providers": { "openai": {
            "baseUrl": format!("{origin}/v1"),
            "models": [{ "id": "e2e-model", "api": "openai-completions" }],
        } } })
        .to_string(),
    )
    .expect("models");
    std::fs::write(
        agent.join("auth.json"),
        json!({ "openai": { "type": "api_key", "key": "key-default" } }).to_string(),
    )
    .expect("auth");
    std::fs::write(
        agent.join("auth-accounts.json"),
        json!({ "version": 1, "providers": { "openai": [{
            "id": "c_00000000e2e0work", "label": "work", "addedAt": 0,
            "credential": { "type": "api_key", "key": "key-work" },
        }] } })
        .to_string(),
    )
    .expect("auth accounts");
    // The `work` profile maps the provider to the named credential.
    std::fs::create_dir_all(agent.join("profiles")).expect("profiles dir");
    std::fs::write(
        agent.join("profiles/work.json"),
        json!({ "version": 1, "credentials": { "openai": "c_00000000e2e0work" }, "settings": {} })
            .to_string(),
    )
    .expect("profile");
    // The pane's whole environment, so nothing ambient (provider keys, the user's HOME, a
    // daemon socket) reaches the product.
    let launcher = dir.join("launch.sh");
    let quote = |path: &Path| format!("'{}'", path.display());
    std::fs::write(
        &launcher,
        format!(
            "cd {project}\nexec env -i PATH=/usr/bin:/bin HOME={home} TERM=xterm-256color \
             LANG=C.UTF-8 DO_NOT_TRACK=1 PI_OFFLINE=1 PRIME_AGENT_DAEMON_SOCKET={socket} \
             {binary} \"$@\"\n",
            project = quote(&project),
            home = quote(&home),
            socket = quote(&dir.join("daemon.sock")),
            binary = quote(Path::new(env!("CARGO_BIN_EXE_prime-agent"))),
        ),
    )
    .expect("launcher");
    launcher
}

/// Start the product with `args` in a private tmux pane against the seeded agent dir.
fn start(dir: &Path, origin: &str, args: &str) -> Pane {
    let pane = Pane {
        dir: dir.to_path_buf(),
        socket: dir.join("tmux.sock"),
        launcher: seed(dir, origin),
    };
    // The server's one option, set before the pane starts (after `new-session` it would race a
    // product that exits at once): a pane whose product exits is kept with its last screen and
    // exit status.
    let config = dir.join("tmux.conf");
    std::fs::write(&config, "set-option -g remain-on-exit on\n").expect("tmux config");
    let quote = |path: &Path| format!("'{}'", path.display());
    let command = format!("sh {} {args}", quote(&pane.launcher));
    let started = pane.tmux(&[
        "-f",
        &config.to_string_lossy(),
        "new-session",
        "-d",
        "-s",
        "main",
        "-x",
        "120",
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

#[test]
fn a_session_pinned_to_a_named_credential_sends_only_that_key() {
    let dir = tempfile::TempDir::new_in(
        pa_types::platform::canonicalize(std::env::temp_dir()).expect("temp root"),
    )
    .expect("temp dir");
    let (origin, bearers) = completions_fixture();
    let pane = start(dir.path(), &origin, "--credential work");
    pane.wait("the composer", |screen| screen.contains("e2e-model"));
    pane.submit("hello");
    pane.wait("the answer", |screen| screen.contains("pinned answer"));
    let sent = bearers.lock().unwrap().clone();
    assert!(!sent.is_empty(), "no request reached the fixture");
    assert!(
        sent.iter().all(|bearer| bearer == "Bearer key-work"),
        "every request carries the pinned key: {sent:?}"
    );
    pane.submit("/model");
    pane.wait("the picker's account", |screen| {
        screen
            .lines()
            .any(|line| line.contains("e2e-model") && line.contains("account: work"))
    });
}

#[test]
fn a_new_session_under_a_profile_uses_the_profiles_credential() {
    let dir = tempfile::TempDir::new_in(
        pa_types::platform::canonicalize(std::env::temp_dir()).expect("temp root"),
    )
    .expect("temp dir");
    let (origin, bearers) = completions_fixture();
    let pane = start(dir.path(), &origin, "--profile work");
    // The top bar tags the profile beside the chat name.
    pane.wait("the profile tag", |screen| {
        screen.lines().any(|line| line.trim() == "pin-chat  [work]")
    });
    pane.submit("hello");
    pane.wait("the answer", |screen| screen.contains("pinned answer"));
    let sent = bearers.lock().unwrap().clone();
    assert!(!sent.is_empty(), "no request reached the fixture");
    assert!(
        sent.iter().all(|bearer| bearer == "Bearer key-work"),
        "every request carries the profile's credential: {sent:?}"
    );
}

/// Print mode (`-p`, the in-process headless run) honours the same pin: `--credential work` sends
/// only the named credential's key, never the default slot's.
#[test]
fn print_mode_with_a_credential_sends_only_that_key() {
    let dir = tempfile::TempDir::new_in(
        pa_types::platform::canonicalize(std::env::temp_dir()).expect("temp root"),
    )
    .expect("temp dir");
    let (origin, bearers) = completions_fixture();
    let launcher = seed(dir.path(), &origin);
    let mut child = Command::new("sh")
        .arg(&launcher)
        .args(["-p", "hello", "--credential", "work"])
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .expect("the product runs");
    let deadline = Instant::now() + WAIT;
    while child.try_wait().expect("wait").is_none() {
        if Instant::now() >= deadline {
            let _ = child.kill();
            panic!("print mode did not finish within {WAIT:?}");
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let output = child.wait_with_output().expect("output");
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(
        stdout.contains("pinned answer"),
        "stdout: {stdout}\nstderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let sent = bearers.lock().unwrap().clone();
    assert!(
        !sent.is_empty() && sent.iter().all(|bearer| bearer == "Bearer key-work"),
        "every request carries the pinned key: {sent:?}"
    );
}
