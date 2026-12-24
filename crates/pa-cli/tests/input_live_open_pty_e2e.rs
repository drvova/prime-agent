//! Real-pty e2e for the input-latency contract (the operator's
//! "first page fast, time-to-type slow" report + AGENTS.md
//! "Performance and the critical path"): a NEW session's interactive
//! surface must accept keystrokes the moment its startup chrome is
//! mounted — the session open (create, attach, the dock folds, every
//! daemon readiness behind them) runs in the background, so the echo
//! never waits on it (TS `init()`: `ui.start()` is live before
//! `rebindCurrentSession()` awaits). The mock runtime holds the
//! `attach` response until the echo has painted, so an open-gated input
//! path cannot fake a pass.
//!
//! The typed-ahead contract rides the same run: text typed during the
//! stall plus an Enter queued behind the open must submit once the
//! session lands — never lost, never errored.

#![cfg(unix)]

#[path = "support/mock_runtime.rs"]
mod mock_runtime;

use std::io::{Read, Write};
use std::os::fd::{AsRawFd, OwnedFd};
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use nix::fcntl::{fcntl, FcntlArg::F_SETFL, OFlag};
use nix::pty::{openpty, Winsize};
use serde_json::{json, Value};

use mock_runtime::{Answer, MockRuntime};
use pa_tui::interactive::{
    run_interactive, InteractiveOptions, ModelSelection, SessionSelection, UiMode,
};

/// The child-mode socket: set (with the socket path) only when this very
/// binary is re-executed as the product-under-test.
const CHILD_SOCKET_ENV: &str = "PA_INPUT_LIVE_CHILD_SOCKET";

/// The bound on every wait below: a hang guard only, never a measure. The
/// echo's oracle is the held attach, not a clock.
const HANG_GUARD: Duration = Duration::from_secs(60);

/// The pty window the child renders into (a 0x0 pty renders nothing; the
/// grid the echo oracle reads matches the window the child lays out).
const PTY_ROWS: usize = 24;
const PTY_COLS: usize = 80;

/// The child half of the e2e: runs the real interactive loop in terminal
/// mode against the parent's mock runtime. A plain `cargo test` run
/// (no `CHILD_SOCKET_ENV`) passes trivially — only the parent test drives
/// the real path.
#[test]
fn input_live_open_child_mode() {
    let Ok(socket) = std::env::var(CHILD_SOCKET_ENV) else {
        return;
    };
    mock_runtime::use_wire2(std::path::Path::new(&socket));
    let options = child_options(PathBuf::from(socket));
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .expect("tokio runtime");
    let _ = runtime.block_on(run_interactive(options, UiMode::Terminal));
}

/// The pty harnesses serialize: each drives a raw pty; concurrent
/// byte-level waits flake on the shared sandbox CPUs.
static HARNESS_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

/// A keystroke echoes into the rendered surface while the session open is
/// still in flight (the mock holds the attach unanswered until the test
/// releases it), and the typed-ahead text plus the queued Enter submit once
/// the open lands.
#[test]
fn typing_echoes_while_the_session_open_is_stalled() {
    if !session_runner() {
        return;
    }
    match nix::unistd::setsid() {
        Ok(_) => {}
        Err(error) => panic!("the harness could not start a fresh session: {error}"),
    }
    let _lock = match HARNESS_LOCK.lock() {
        Ok(guard) => guard,
        Err(poisoned) => poisoned.into_inner(),
    };
    let commands = Arc::new(Mutex::new(Vec::new()));
    let mut harness = InputLiveHarness::start(Arc::clone(&commands));

    // The startup chrome (the new chat's brand splash) paints first: the
    // surface is mounted and in raw mode by then.
    harness.wait_from_start("prime agent", "the startup chrome painted");

    // The open is in flight: the mock holds its attach unanswered.
    harness
        .attach_held
        .recv_timeout(HANG_GUARD)
        .expect("the session open reached its attach");

    // Type while the open is held. The red-first oracle is the held attach
    // itself: once the echo has painted, the attach must still be
    // unanswered. An open-gated input path cannot fake this — its first
    // echo frame can only follow the attach's answer, which the test has
    // not released.
    harness.type_text("zzq");
    harness.wait_from_start("zzq", "the keystroke echoed while the open was held");
    assert!(
        !harness
            .attach_answered
            .load(std::sync::atomic::Ordering::SeqCst),
        "the keystroke echoed only after the attach was answered: the input path was open-gated"
    );

    // The queued submit: the typed-ahead text plus Enter ride the opening
    // phase's queue and dispatch once the session lands.
    harness.type_text("\r");

    // Let the held attach land and the fold run.
    harness.release_open();
    harness.wait_from_start(
        "openprobe settled answer",
        "the attach's content frame painted",
    );

    // The typed-ahead submit was delivered: the mock runtime saw the
    // prompt carrying the typed text.
    let deadline = Instant::now() + HANG_GUARD;
    let submitted = loop {
        if let Some(found) = find_prompt_with(&commands, "zzq") {
            break found;
        }
        if Instant::now() > deadline {
            let seen = commands.lock().expect("commands").clone();
            panic!("the typed-ahead submit never reached the daemon; commands seen: {seen:?}");
        }
        std::thread::sleep(Duration::from_millis(50));
    };
    let _ = submitted;

    // The harness drops here: the child dies with the test on every path.
}

/// Whether this runner is attached to a controlling-terminal session (the
/// child re-exec needs a session it can leave and re-enter safely).
fn session_runner() -> bool {
    // SAFETY: tcgetpgrp only queries the fd's foreground process group.
    let foreground = unsafe { libc::tcgetpgrp(0) };
    if foreground < 0 {
        eprintln!(
            "no controlling-terminal session on the runner (tcgetpgrp(fd 0) \
             failed); skipping the input-live open e2e — it needs a \
             controlling-terminal session to drive the pty child"
        );
        return false;
    }
    true
}

/// One pty-backed product child plus the mock runtime it opens against.
struct InputLiveHarness {
    child: Child,
    server: Option<std::thread::JoinHandle<()>>,
    /// Whether the mock's `accept` landed: `Drop` joins the serve thread
    /// only then, so a child that dies before connecting cannot hang the
    /// teardown on the still-accepting listener.
    connected: Arc<std::sync::atomic::AtomicBool>,
    /// Told when the mock holds the open's `attach`.
    attach_held: std::sync::mpsc::Receiver<()>,
    /// Set once the mock answered the `attach`.
    attach_answered: Arc<std::sync::atomic::AtomicBool>,
    /// The held `attach` is answered once this is dropped (`Drop` drops it
    /// first, so the serve thread never stays held on the gate).
    release: Option<std::sync::mpsc::Sender<()>>,
    master: PtyReader,
    /// The socket's temp dir, declared last so it drops after the child is
    /// reaped and removes the dir on every exit path.
    _socket_dir: tempfile::TempDir,
}

impl InputLiveHarness {
    fn start(commands: Arc<Mutex<Vec<String>>>) -> InputLiveHarness {
        let dir = tempfile::TempDir::new().expect("temp dir");
        let socket = dir.path().join("tui.sock");
        let connected = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let attach_answered = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let (held, attach_held) = std::sync::mpsc::channel();
        let (release, gate) = std::sync::mpsc::channel();
        let mock = MockRuntime::bind(&socket);
        let server = {
            let connected = Arc::clone(&connected);
            let open = HeldOpen {
                held,
                gate,
                answered: Arc::clone(&attach_answered),
            };
            Some(std::thread::spawn(move || {
                serve(&mock, &commands, &connected, &open);
            }))
        };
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
        let child = spawn_child(&socket, &pty.slave);
        InputLiveHarness {
            child,
            server,
            connected,
            attach_held,
            attach_answered,
            release: Some(release),
            master: PtyReader::new(pty.master),
            _socket_dir: dir,
        }
    }

    fn type_text(&mut self, text: &str) {
        // The typed bytes must land on the child's stdin (the pty slave):
        // write to the master.
        self.master.write_typed(text);
    }

    /// Wait for a needle in the rendered grid.
    fn wait_from_start(&mut self, needle: &str, what: &str) {
        self.master.wait_for(needle, what, HANG_GUARD);
    }

    /// Let the mock answer the held `attach`.
    fn release_open(&mut self) {
        self.release = None;
    }
}

impl Drop for InputLiveHarness {
    fn drop(&mut self) {
        // The teardown runs on every exit path — including the panic
        // unwinds the oracles below produce — so no product child ever
        // outlives the test that spawned it. The child's death ends the
        // mock's read loop (the serve thread joins only when its accept
        // landed; a child that died pre-connect leaves the listener
        // thread to the process exit instead of hanging the drop). The held
        // attach is released first, so the serve thread is never left on
        // its gate.
        self.release = None;
        let _ = self.child.kill();
        let _ = self.child.wait();
        if self.connected.load(std::sync::atomic::Ordering::SeqCst) {
            if let Some(server) = self.server.take() {
                let _ = server.join();
            }
        }
    }
}

/// The rendered screen (a minimal ANSI grid renderer, the probe doc's
/// detection method): the TUI draws char-by-char with cursor moves, so a
/// needle must be matched against the RENDERED grid — a raw byte search
/// false-negatives whenever the wordmark, a name, or an editor echo is
/// painted glyph-by-glyph with cursor hops between them.
struct PtyReader {
    file: std::fs::File,
    /// The raw byte stream (kept for the panic dump).
    output: Vec<u8>,
    rows: usize,
    cols: usize,
    grid: Vec<Vec<char>>,
    row: usize,
    col: usize,
}

impl PtyReader {
    fn new(master: OwnedFd) -> PtyReader {
        let fd = master.as_raw_fd();
        fcntl(fd, F_SETFL(OFlag::O_NONBLOCK)).expect("pty master non-blocking");
        PtyReader {
            file: master.into(),
            output: Vec::new(),
            rows: PTY_ROWS,
            cols: PTY_COLS,
            grid: vec![vec![' '; PTY_COLS]; PTY_ROWS],
            row: 0,
            col: 0,
        }
    }

    fn write_typed(&mut self, text: &str) {
        self.file.write_all(text.as_bytes()).expect("type text");
    }

    fn put(&mut self, ch: char) {
        if self.row < self.rows && self.col < self.cols {
            self.grid[self.row][self.col] = ch;
        }
        self.col = (self.col + 1).min(self.cols - 1);
    }

    /// Feed the raw bytes through the grid: text lands at the cursor, CSI
    /// cursor/erase sequences move or clear it, and every other escape
    /// (SGR, private modes, OSC) is consumed.
    fn feed(&mut self, data: &[u8]) {
        let bytes = data;
        let mut i = 0;
        while i < bytes.len() {
            let byte = bytes[i];
            if byte == 0x1b {
                match bytes.get(i + 1) {
                    Some(b'[') => {
                        // CSI: consume the parameter bytes, then the final.
                        let mut j = i + 2;
                        let start = j;
                        while j < bytes.len() && !(0x40..=0x7e).contains(&bytes[j]) {
                            j += 1;
                        }
                        if j >= bytes.len() {
                            break;
                        }
                        self.csi(&String::from_utf8_lossy(&bytes[start..j]), bytes[j]);
                        i = j + 1;
                    }
                    Some(b']') => {
                        // OSC: consumed through its BEL or ST terminator
                        // (a fresh ESC starts a new sequence instead).
                        let mut j = i + 2;
                        let mut consumed = false;
                        while j < bytes.len() {
                            if bytes[j] == 0x07 {
                                i = j + 1;
                                consumed = true;
                                break;
                            }
                            if bytes[j] == 0x1b {
                                let terminator = bytes.get(j + 1) == Some(&b'\\');
                                i = if terminator { j + 2 } else { j };
                                consumed = true;
                                break;
                            }
                            j += 1;
                        }
                        if !consumed {
                            i = j;
                        }
                    }
                    // A two-byte escape the grid does not model (ESC (, ESC =,
                    // ...): skip the pair.
                    Some(_) => i += 2,
                    None => break,
                }
                continue;
            }
            match byte {
                b'\n' => {
                    self.row = (self.row + 1).min(self.rows - 1);
                    i += 1;
                }
                b'\r' => {
                    self.col = 0;
                    i += 1;
                }
                byte if byte < 0x20 => i += 1,
                byte if byte < 0x80 => {
                    self.put(byte as char);
                    i += 1;
                }
                _ => {
                    // Multi-byte UTF-8: decode the full code point.
                    let len = if byte < 0xe0 {
                        2
                    } else if byte < 0xf0 {
                        3
                    } else {
                        4
                    };
                    let end = (i + len).min(bytes.len());
                    if let Ok(text) = std::str::from_utf8(&bytes[i..end]) {
                        if let Some(ch) = text.chars().next() {
                            self.put(ch);
                        }
                    }
                    i = end;
                }
            }
        }
    }

    fn csi(&mut self, params: &str, final_byte: u8) {
        let params = params.trim_start_matches(['?', '>', '<', '=']);
        let number = |index: usize, default: usize| -> usize {
            params
                .split(';')
                .nth(index)
                .and_then(|value| value.parse::<usize>().ok())
                .unwrap_or(default)
        };
        match final_byte {
            b'H' | b'f' => {
                self.row = number(0, 1).saturating_sub(1).min(self.rows - 1);
                self.col = number(1, 1).saturating_sub(1).min(self.cols - 1);
            }
            b'A' => self.row = self.row.saturating_sub(number(0, 1)),
            b'B' => self.row = (self.row + number(0, 1)).min(self.rows - 1),
            b'C' => self.col = (self.col + number(0, 1)).min(self.cols - 1),
            b'D' => self.col = self.col.saturating_sub(number(0, 1)),
            b'G' => self.col = number(0, 1).saturating_sub(1).min(self.cols - 1),
            b'J' => {
                let mode = number(0, 0);
                if mode == 2 || mode == 3 {
                    self.grid = vec![vec![' '; self.cols]; self.rows];
                }
            }
            _ => {}
        }
    }

    /// The rendered grid as text (trailing blanks trimmed per row).
    fn rendered(&self) -> String {
        self.grid
            .iter()
            .map(|row| row.iter().collect::<String>())
            .collect::<Vec<_>>()
            .join("\n")
    }

    /// Drain the master until the needle appears in the RENDERED grid,
    /// bounded by the given hang guard.
    fn wait_for(&mut self, needle: &str, what: &str, guard: Duration) {
        let deadline = Instant::now() + guard;
        loop {
            if self.rendered().contains(needle) {
                return;
            }
            let mut buffer = [0u8; 8192];
            match self.file.read(&mut buffer) {
                Ok(0) | Err(_) => {}
                Ok(n) => {
                    self.output.extend_from_slice(&buffer[..n]);
                    self.feed(&buffer[..n]);
                }
            }
            if Instant::now() > deadline {
                let screen = self.rendered();
                let stream = String::from_utf8_lossy(&self.output);
                panic!("timeout waiting for {what} (needle {needle:?}); rendered screen:\n{screen}\npty stream:\n{stream}");
            }
            std::thread::sleep(Duration::from_millis(20));
        }
    }
}

/// The mock's recorded requests: one line per received request, the prompt's as a publish.
fn find_prompt_with(commands: &Arc<Mutex<Vec<String>>>, text: &str) -> Option<String> {
    commands
        .lock()
        .expect("commands")
        .iter()
        .find(|line| {
            line.starts_with(&format!("{}: ", mock_runtime::PUBLISH)) && line.contains(text)
        })
        .cloned()
}

/// A child process group of this very binary, re-executed in child mode
/// with the pty slave as its terminal and no tmux.
fn spawn_child(socket: &std::path::Path, slave: &OwnedFd) -> Child {
    fn make_process_group() -> std::io::Result<()> {
        nix::unistd::setpgid(nix::unistd::Pid::from_raw(0), nix::unistd::Pid::from_raw(0))?;
        Ok(())
    }
    let mut command = Command::new(std::env::current_exe().expect("test binary"));
    command
        .arg("--exact")
        .arg("input_live_open_child_mode")
        .env(CHILD_SOCKET_ENV, socket)
        .env_remove("TMUX")
        .stdin(slave_as_stdio(slave))
        .stdout(slave_as_stdio(slave))
        .stderr(slave_as_stdio(slave));
    // SAFETY: the pre_exec hook is the supported std seam for
    // process-group setup; it runs post-fork pre-exec in the child only
    // and cannot disturb this process.
    unsafe { command.pre_exec(make_process_group) };
    command.spawn().expect("spawn child")
}

fn slave_as_stdio(slave: &OwnedFd) -> Stdio {
    slave.try_clone().expect("clone pty slave").into()
}

fn child_options(socket: PathBuf) -> InteractiveOptions {
    InteractiveOptions {
        models: None,
        socket_path: socket,
        cwd: PathBuf::from("/tmp"),
        session_dir: None,
        script_path: None,
        model_selection: ModelSelection::default(),
        model_catalog: Vec::new(),
        model_configured_providers: std::collections::HashSet::default(),
        model_recent_models: Vec::new(),
        default_thinking_level: None,
        no_session: false,
        // The fresh-launch flow: a NEW session, so the startup chrome
        // mounts before the open (the exact surface the report measured).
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

/// The mock's hold on the open: its `attach` waits on `gate` until the test
/// releases it.
struct HeldOpen {
    held: std::sync::mpsc::Sender<()>,
    gate: std::sync::mpsc::Receiver<()>,
    answered: Arc<std::sync::atomic::AtomicBool>,
}

/// The runtime stand-in: `session.create` answers immediately, `session.attach` is held until the
/// test releases it, everything else answers generically. Every received request is recorded for
/// the typed-ahead submit assertion.
fn serve(
    mock: &MockRuntime,
    commands: &Arc<Mutex<Vec<String>>>,
    connected: &std::sync::atomic::AtomicBool,
    open: &HeldOpen,
) {
    let (stream, _) = mock.listener().accept().expect("accept");
    connected.store(true, std::sync::atomic::Ordering::SeqCst);
    let identity = mock_runtime::identity(&["kernel_bash_activity"]);
    mock_runtime::serve_connection(stream, &identity, None, |request| {
        commands
            .lock()
            .expect("commands")
            .push(format!("{}: {}", request.name, request.args));
        match request.name {
            "session.create" => Answer::Result(mock_runtime::created()),
            "session.attach" => {
                // The hold: the open is provably in flight while the
                // keystrokes are expected to echo. The gate opens when the
                // test drops its sender (`recv` then fails), on every path.
                let _ = open.held.send(());
                let _ = open.gate.recv();
                open.answered
                    .store(true, std::sync::atomic::Ordering::SeqCst);
                Answer::Result(attach_data())
            }
            _ => Answer::Default,
        }
    });
}

/// The attach result: one live session whose transcript carries a marker
/// row — the content frame the fold paints once the stall ends.
fn attach_data() -> Value {
    mock_runtime::attached(
        "input live probe",
        Some("faux-1"),
        &[
            json!({ "role": "user", "content": "openprobe marker question", "timestamp": 1 }),
            json!({ "role": "assistant", "content": "openprobe settled answer", "provider": "scripted", "model": "faux-1", "timestamp": 2 }),
        ],
    )
}
