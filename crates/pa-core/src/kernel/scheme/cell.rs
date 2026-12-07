//! One cell of a session's Scheme kernel: what it shows on its result card,
//! the output it prints, and how it runs, stops, or moves to the background.
//!
//! # Recording into the running cell (the API for host functions)
//!
//! A host function called from Scheme runs on the cell's own thread, so it
//! finds its cell with [`current`] and needs nothing passed to it:
//!
//! ```ignore
//! if let Some(cell) = cell::current() {
//!     cell.record(CellRecord::Diff(diff));     // shown on the result card
//!     let stopped = cell.signal();             // cancelled when the cell is stopped
//!     let shell = &cell.session().shell_path;  // the session's settings
//! }
//! ```
//!
//! [`CellRecord`] lists everything a result card can carry; the records land
//! on the cell's [`ExecuteResult`] in the order they were made. `current()`
//! is `None` on any other thread (one Scheme started itself, a test calling a
//! host function directly): there is no card to record on then.
//!
//! Scheme-side wrappers record through `(%cell operation argument ...)`:
//! `"todo"`, `"question"`, `"agent-message"` and `"transcript-read"` each
//! take the display record the Python kernel emitted for it.
//!
//! # Long cells
//!
//! A session has one engine, and it runs one stretch of a cell at a time. In
//! a session with a cell yield window (daemon-backed; see
//! [`crate::kernel::cell_window`]), a cell still running when its window ends
//! is not stopped: the call returns with the cell's id, the cell goes on in
//! the background, and its end is announced by a `cell.completed` host
//! request (the `[cell-done]` notice). While a background cell waits on a
//! host request it is parked off the engine (`parking`) and other cells run;
//! a background cell that computes, or waits in a native, keeps the engine,
//! and every other cell waits for it for its own window and is then refused
//! without having run, except the control forms on a background cell,
//! `(job-status id)`, `(job-wait id [seconds])`, `(job-cancel id)` and
//! `(job-list kind: "cell")`, which the kernel answers itself when one of
//! them is the whole cell. Without a window, the model's `timeout`
//! interrupts the cell instead.

use std::cell::RefCell;
use std::collections::VecDeque;
use std::fmt::Write as _;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail};
use serde_json::{json, Value};

use super::engine::{Arity, Interrupter, KernelEngine, Reply, Shape, Stream};
use super::{SessionEngine, SessionEnvironment};
use crate::kernel::call_policy::{CallKind, NativeFamily};
use crate::kernel::shared::{
    parse_sent_agent_message, BackgroundCellFact, CellWaitFact, ConcurrencyFact,
    HostRequestHandlers, HostRequestPayload, KernelBashCommands, KernelCommandFailure,
    KernelDiffDisplay, KernelSentAgentMessage, LateSentAgentMessageCallback, StepBudgetFact,
    DEFAULT_MAX_OUTPUT_CHARS, MAX_ATTACHMENT_DATA_CHARS,
};
use crate::tools::kernel_cell::{
    ExecuteResult, ExecuteStatus, KernelAttachment, KernelErrorInfo, KernelExecuteOptions,
    COMMAND_ENDED_STREAM, COMMAND_STREAM,
};
use crate::tools::tool_definition::AbortSignal;
use parking::{Parking, Stretch};

/// Bytes of a cell's output kept for its result: enough for the result's
/// character cap whatever the characters are.
const OUTPUT_KEPT_BYTES: usize = DEFAULT_MAX_OUTPUT_CHARS * 4;
/// Bytes of a background cell's newest output kept for a later read.
const BACKGROUND_OUTPUT_BYTES: usize = 1_000_000;
/// Finished background cells kept for a later read before the oldest is dropped.
const FINISHED_KEPT: usize = 64;
/// The newest output a `[cell-done]` notice carries.
const NOTICE_TAIL_LINES: usize = 20;
const NOTICE_TAIL_CHARS: usize = 2000;
/// Characters of a cell's first command kept for its card.
const COMMAND_SHOWN_CHARS: usize = 1000;
/// The shortest time between two pieces of a cell's output on its call's
/// stream: what the cell prints in between goes out as one piece.
const STREAM_INTERVAL: Duration = Duration::from_millis(100);
/// How long `(job-cancel id)` waits for the cell to end before answering.
const CANCEL_WAIT: Duration = Duration::from_secs(5);
/// How long the cell of a session whose lifetime ended is interrupted for
/// before its thread is given up on.
const END_WATCH: Duration = Duration::from_secs(60);
/// The longest `(job-wait id seconds)`.
const MAX_WAIT_SECONDS: f64 = 600.0;
/// How long `(job-wait id)` waits when it names no time.
const DEFAULT_WAIT_SECONDS: f64 = 10.0;

/// The Scheme side of the cell API, defined in every session engine after
/// its `%cell` primitive is registered and the host bridge is loaded.
pub(super) const CELL_API: &str = r##"
;; Load image files (PNG, JPEG, GIF, WebP) into the model's context so it can
;; see them; a line saying what was loaded and, for each image that was
;; changed to fit (scaled, re-encoded as PNG or JPEG, padded), how its
;; coordinates map back to the file. crop: (list x y w h) loads that region
;; of one image, in its pixels, at full detail. A PDF loads its pages rendered
;; as images: the first, or those pages: names (a number, a list of them, or
;; a string such as "2-5"), at most 10 in a call. ask: question shows the
;; images and the question to a model that sees images in a request of their
;; own and returns its answer instead of loading them. On a session whose
;; model takes no images, the imageModel setting's model describes them as
;; text instead. The files are not changed. Raises when no model that sees
;; images is available, a path is not a readable image or PDF, a page is past
;; the PDF's last, or the region is not inside its image.
;; A keyword: the symbol `name:` the front end reads `name:` as.
(define (%attach-option? value)
  (and (symbol? value) (%starts-with? (symbol->string value) "#:")))
;; crop:, pages: and ask: are bound and also left in the rest list,
;; where this loop drops them from the paths and refuses any other option, or
;; one given twice (a contract does not check a function with a rest
;; parameter).
(define/kw (attach-image crop: [crop #f] pages: [pages #f] ask: [ask #f] . arguments)
  (let loop ([rest arguments] [paths '()] [given '()])
    (cond
      [(null? rest) (%attach-images (reverse paths) crop pages ask)]
      [(%attach-option? (car rest))
       (let* ([option (car rest)] [name (%print option 'write)])
         (unless (memq option (list crop: pages: ask:))
           (error 'attach-image (string-append "unknown option " name
                                 "; its options are crop: (list x y w h), pages: (a page number, a list of them, or a string such as \"2-5\") and ask: question")))
         (when (memq option given)
           (error 'attach-image (string-append "option " name " is given twice: pass it once")))
         (when (null? (cdr rest))
           (error 'attach-image (string-append "option " name " has no value: write " name
                                 (cond
                                   [(eq? option crop:) " followed by (list x y w h)"]
                                   [(eq? option pages:) " followed by a page number, a list of them, or a string such as \"2-5\""]
                                   [else " followed by a question string"]))))
         (loop (cddr rest) paths (cons option given)))]
      [else (loop (cdr rest) (cons (car rest) paths) given)])))
(define (%attach-images paths crop pages ask)
  (when (null? paths)
    (error 'attach-image "pass at least one image path"))
  (let* ([model (%host-request "model.info" (%hash 'type "model.info"))]
         [input (%field model 'input #f)])
    (%cell "attach-images" paths crop pages ask (and (list? input) (member "image" input) #t))))
"##;

/// The most MCP text results one cell's card keeps (`mcpTexts`): later ones only reach the
/// model, as every result does.
const MAX_MCP_TEXTS: usize = 8;

/// The most fan-outs one result card lists; a cell that runs more in a loop
/// shows its first ones.
const MAX_FAN_OUTS: usize = 16;

thread_local! {
    /// The cell this thread is running.
    static CURRENT: RefCell<Option<CellHandle>> = const { RefCell::new(None) };
}

/// The cell the calling thread is running: `Some` inside a host function
/// that Scheme called from a cell, `None` anywhere else.
pub(crate) fn current() -> Option<CellHandle> {
    CURRENT.with(|current| current.borrow().clone())
}

/// One thing a cell shows on its result card, as the Python kernel's display
/// events carried it.
#[derive(Debug, Clone)]
pub(crate) enum CellRecord {
    /// The session todo list after a change (`{items}`): the last one wins.
    TodoList(Value),
    /// One settled question: `{text, status, answer}`.
    Question(Value),
    /// One sent agent message's receipt. Sent after the cell's call returned
    /// (a background cell), it goes to the session's late-message handler.
    SentAgentMessage(KernelSentAgentMessage),
    /// One transcript read: `{returned, first, total, roles}` and `agent`.
    TranscriptRead(Value),
    /// One MCP tool call that answered with plain text (not JSON): `{server, tool, text}`, the
    /// text bounded, for the card to render as Markdown. Display only: the model reads the
    /// call's value, never this.
    McpText(Value),
    /// One image loaded into the model's context.
    Attachment(KernelAttachment),
    /// One file edit.
    Diff(KernelDiffDisplay),
    /// One file `fs-read` read (its absolute path).
    FileRead { path: String },
    /// One shell command the cell started, and whether it was elevated.
    BashCommand { command: String, elevated: bool },
    /// One bounded wait on a command (the Python kernel's `bash-wait`
    /// record): `completed` when the command finished inside the wait, not
    /// when the wait ended first and the command runs on.
    BashWait { completed: bool },
    /// One command the cell waited for that failed: its output is where the
    /// cell's error context looks for source locations.
    CommandFailure(KernelCommandFailure),
    /// One fan-out (`par-map`, `par`, or a `map` the kernel overlapped):
    /// `{kind, count, tasks: [{status, durationMs}]}` (`scheduler`).
    FanOut(Value),
}

/// A running cell, shared by the kernel and the host functions it calls.
#[derive(Clone)]
pub(crate) struct CellHandle(Arc<Cell>);

struct Cell {
    id: String,
    signal: AbortSignal,
    session: Arc<SessionEnvironment>,
    /// What the cell prints, for the call's stream, in pieces of whole characters.
    stream: tokio::sync::mpsc::UnboundedSender<Piece>,
    state: Mutex<CellState>,
    /// Set when the cell was reported as not leaving the engine
    /// ([`StuckCellSink`]): its session's end does not wait for it.
    stuck: AtomicBool,
    /// The cell's waits inside its turn, which its yield window does not count.
    hold: Mutex<Hold>,
    /// Told when a wait starts or ends.
    hold_changed: tokio::sync::Notify,
    /// Where the cell stands with the engine (`parking`).
    parking: Parking,
}

/// A cell's waits inside its turn: for the user's answer (`ask`) or for a
/// condition (`job-wait until:`). The yield window does not run while the cell
/// waits, so a cell that waits ends inside its call instead of moving to the
/// background while the user is still being asked.
#[derive(Default)]
struct Hold {
    /// How many waits are open.
    open: usize,
    /// When the first open wait started.
    since: Option<Instant>,
    /// The latest time an open wait ends by itself; `None` while one waits
    /// with no bound (a question).
    bound: Option<Instant>,
    /// What the waits that ended took.
    total: Duration,
}

/// One piece of a running cell's call stream.
enum Piece {
    /// What the cell printed to one port.
    Printed(Stream, String),
    /// The newest output of the command the cell is waiting for, which
    /// replaces the one before (`Some`, empty while it has printed nothing),
    /// or the end of that wait (`None`). Display only: it never reaches the
    /// cell's result.
    Command(Option<String>),
}

/// What a cell printed to one port while its call waited.
#[derive(Default)]
struct Printed {
    /// The first [`OUTPUT_KEPT_BYTES`], for the result.
    kept: Vec<u8>,
    /// Bytes printed after `kept` was full: not kept, only counted.
    dropped: usize,
    /// Bytes not yet streamed: the start of a split character.
    unstreamed: Vec<u8>,
}

#[derive(Default)]
struct CellState {
    /// What the cell has shown so far; taken when its call returns.
    shown: ExecuteResult,
    output: Printed,
    errors: Printed,
    /// The failed commands the cell waited for; taken when its call returns.
    command_failures: Vec<KernelCommandFailure>,
    /// The call has returned: nothing more reaches its result.
    settled: bool,
    late: Option<LateSentAgentMessageCallback>,
    /// The files the cell edited after its call returned, in order.
    late_edits: Vec<String>,
    /// The newest [`BACKGROUND_OUTPUT_BYTES`] printed to either port after
    /// the call returned.
    background_output: VecDeque<u8>,
    background_output_dropped: bool,
}

impl CellHandle {
    /// The cell's id: unique in the process, the same for the whole cell.
    pub(crate) fn id(&self) -> &str {
        &self.0.id
    }

    /// Cancelled when the cell is aborted, timed out, cancelled, or its
    /// kernel is killed. A host function that blocks must return when it is.
    pub(crate) fn signal(&self) -> AbortSignal {
        self.0.signal.clone()
    }

    /// Start a wait inside the turn that ends by itself at `bound` (`None`:
    /// when [`Self::release`] ends it): the cell's yield window stops
    /// running until the wait ends. Each call needs one [`Self::release`].
    pub(crate) fn hold(&self, bound: Option<Instant>) {
        let mut hold = self.0.hold.lock().unwrap_or_else(PoisonError::into_inner);
        hold.bound = match (hold.open, hold.bound, bound) {
            (0, _, bound) => bound,
            (_, Some(open), Some(bound)) => Some(open.max(bound)),
            (_, None, _) | (_, _, None) => None,
        };
        hold.open += 1;
        hold.since.get_or_insert_with(Instant::now);
        drop(hold);
        self.0.hold_changed.notify_one();
    }

    /// End a wait [`Self::hold`] started.
    pub(crate) fn release(&self) {
        let mut hold = self.0.hold.lock().unwrap_or_else(PoisonError::into_inner);
        hold.open = hold.open.saturating_sub(1);
        if hold.open == 0 {
            if let Some(since) = hold.since.take() {
                hold.total += since.elapsed();
            }
            hold.bound = None;
        }
        drop(hold);
        self.0.hold_changed.notify_one();
    }

    /// When the yield window that would end at `window_end` without waits
    /// ends now: later by what the cell's waits took, and by an open wait
    /// up to its bound. `None` while a wait with no bound is open.
    fn window_end(&self, window_end: Instant) -> Option<Instant> {
        let hold = self.0.hold.lock().unwrap_or_else(PoisonError::into_inner);
        let window_end = window_end + hold.total;
        match (hold.since, hold.bound) {
            (None, _) => Some(window_end),
            (Some(_), None) => None,
            (Some(since), Some(bound)) => Some(window_end + bound.saturating_duration_since(since)),
        }
    }

    /// Resolves once the cell's call has returned and it runs in the
    /// background (at once if it has): a wait on the engine then parks.
    pub(super) async fn moved_to_background(&self) {
        self.0.parking.moved().await;
    }

    /// The cell parks on `tickets`: it leaves the engine and its thread
    /// waits for one of their replies.
    pub(super) fn park(&self, tickets: Vec<u64>) {
        self.0.parking.park(tickets);
    }

    /// The settings of the session the cell belongs to.
    pub(crate) fn session(&self) -> &SessionEnvironment {
        &self.0.session
    }

    /// Show the newest output of the command the cell is waiting for on its
    /// call's stream (`Some`), or that the wait ended (`None`). Nothing is
    /// shown once the call has returned: a cell in the background has no
    /// card that updates.
    pub(crate) fn show_command_output(&self, tail: Option<String>) {
        let settled = self
            .0
            .state
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .settled;
        if !settled {
            // No one listens once the call has returned.
            let _ = self.0.stream.send(Piece::Command(tail));
        }
    }

    /// Put `record` on the cell's result card. After the cell's call
    /// returned there is no card: a sent agent message goes to the session's
    /// late-message handler, an edited file is named by the cell's
    /// completion notice, and any other record is dropped. A command teaches
    /// the project card either way.
    pub(crate) fn record(&self, record: CellRecord) {
        // The project card learns the build and test commands cells run,
        // whether or not the cell's call is still waiting.
        if let CellRecord::BashCommand { command, .. } = &record {
            if let Some(card) = crate::project_card::ProjectCard::registered(&self.0.session.cwd) {
                card.observe_command(command);
            }
        }
        let mut state = self.0.state.lock().unwrap_or_else(PoisonError::into_inner);
        if state.settled {
            let late = state.late.clone();
            match (record, late) {
                (CellRecord::SentAgentMessage(message), Some(late)) => {
                    drop(state);
                    late(message);
                }
                // The card is gone, so the cell's completion notice names
                // the files it edited since.
                (CellRecord::Diff(diff), _) => {
                    if !state.late_edits.contains(&diff.path) {
                        state.late_edits.push(diff.path);
                    }
                }
                (
                    CellRecord::SentAgentMessage(_)
                    | CellRecord::TodoList(_)
                    | CellRecord::Question(_)
                    | CellRecord::TranscriptRead(_)
                    | CellRecord::McpText(_)
                    | CellRecord::Attachment(_)
                    | CellRecord::FileRead { .. }
                    | CellRecord::BashCommand { .. }
                    | CellRecord::BashWait { .. }
                    | CellRecord::CommandFailure(_)
                    | CellRecord::FanOut(_),
                    _,
                ) => {}
            }
            return;
        }
        let state = &mut *state;
        let shown = &mut state.shown;
        match record {
            CellRecord::TodoList(list) => shown.todo_list = Some(list),
            CellRecord::Question(question) => shown.questions.push(question),
            CellRecord::SentAgentMessage(message) => shown.sent_agent_messages.push(message),
            CellRecord::TranscriptRead(read) => shown.transcript_reads.push(read),
            CellRecord::McpText(_) if shown.mcp_texts.len() >= MAX_MCP_TEXTS => {}
            CellRecord::McpText(text) => shown.mcp_texts.push(text),
            CellRecord::Attachment(attachment)
                if attachment.data.len() > MAX_ATTACHMENT_DATA_CHARS =>
            {
                // As the Python kernel's manager: the image is dropped, the
                // cell fails, and its stderr says why.
                if !shown.stderr.is_empty() {
                    shown.stderr.push('\n');
                }
                // Writing to a string cannot fail.
                let _ = write!(
                    shown.stderr,
                    "attachment dropped: exceeds {MAX_ATTACHMENT_DATA_CHARS} base64 chars"
                );
                shown.status = ExecuteStatus::Error;
            }
            CellRecord::Attachment(attachment) => shown.attachments.push(attachment),
            CellRecord::Diff(diff) => shown.diffs.push(diff),
            CellRecord::FileRead { path } => {
                // The newest read of a file is its place.
                shown.file_reads.retain(|read| *read != path);
                shown.file_reads.push(path);
            }
            CellRecord::BashCommand { command, elevated } => {
                let lines = command
                    .lines()
                    .filter(|line| !line.trim().is_empty())
                    .count();
                if let Some(commands) = shown.bash_commands.as_mut() {
                    commands.count += 1;
                    commands.lines += lines;
                    commands.elevated |= elevated;
                } else {
                    let first = match command.char_indices().nth(COMMAND_SHOWN_CHARS) {
                        Some((end, _)) => {
                            format!("{}\n... [command truncated]", &command[..end])
                        }
                        None => command,
                    };
                    shown.bash_commands = Some(KernelBashCommands {
                        first,
                        count: 1,
                        lines,
                        elevated,
                    });
                }
            }
            CellRecord::BashWait { completed: true } => shown.bash_waits.completed += 1,
            CellRecord::BashWait { completed: false } => shown.bash_waits.yielded += 1,
            CellRecord::CommandFailure(failure) => state.command_failures.push(failure),
            CellRecord::FanOut(_) if shown.fan_outs.len() >= MAX_FAN_OUTS => {}
            CellRecord::FanOut(fan_out) => shown.fan_outs.push(fan_out),
        }
    }

    /// Mark the cell as the one that ends the turn (`rlm.end_turn`).
    ///
    /// # Errors
    ///
    /// The cell's call already returned, so its result cannot carry the mark.
    pub(super) fn end_turn(&self) -> anyhow::Result<Value> {
        let mut state = self.0.state.lock().unwrap_or_else(PoisonError::into_inner);
        if state.settled {
            bail!("rlm.end_turn arrived after its cell settled");
        }
        state.shown.ended_turn = true;
        Ok(json!({ "endedTurn": true }))
    }
}

/// How a background cell ended.
#[derive(Debug, Clone)]
struct CellEnding {
    /// `ok`, `error`, or `interrupted`: the `cell.completed` words.
    status: &'static str,
    /// The value's text, or the error.
    text: String,
    duration_ms: u64,
}

/// Where a background cell's completion notice stands.
#[derive(Default)]
struct Notice {
    /// The model read the cell's end itself.
    read: bool,
    /// The host took the `cell.completed` request.
    accepted: bool,
    /// `cell.consumed` was sent for it.
    withdrawn: bool,
}

/// A cell that outlived its call.
struct BackgroundCell {
    cell: CellHandle,
    started: Instant,
    ended: tokio::sync::watch::Sender<Option<CellEnding>>,
    notice: Mutex<Notice>,
}
/// How long an interrupted cell's thread may take to return before the cell
/// is reported as stuck.
pub(super) const STUCK_CELL_GRACE: Duration = Duration::from_secs(20);

/// Overrides [`STUCK_CELL_GRACE`] in milliseconds.
const STUCK_CELL_GRACE_ENV: &str = "PRIME_AGENT_STUCK_CELL_GRACE_MS";

/// Told when a cell's thread outlives its interrupt, with one line saying
/// so. A process that hosts several sessions sets one on each session's
/// [`pa_types::session_scope::SessionScope`] and ends the session it names:
/// the engine the stuck thread holds can never run another cell.
pub struct StuckCellSink(pub Box<dyn Fn(&str) + Send + Sync>);

/// Why the kernel stopped a cell its call was waiting for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Stop {
    Aborted,
    TimedOut,
}

/// How a call's wait for its cell ended.
enum Waited {
    /// The cell ended: its value as text, or its error.
    Ended(Result<Result<Option<String>, String>, tokio::task::JoinError>),
    Stopped(Stop),
    /// The yield window ended first: the cell goes on in the background.
    Outlived,
}

/// One of the forms that reads or steers a background cell.
enum Control {
    Status(String),
    Wait(String, f64),
    Cancel(String),
    List,
}

/// Stops the cell a call was waiting for when the call is dropped mid-wait.
struct StopOnDrop {
    cells: Arc<Cells>,
    /// The cell to stop; `None` once the wait has ended by itself.
    cell: Option<CellHandle>,
}

impl Drop for StopOnDrop {
    fn drop(&mut self) {
        if let Some(cell) = &self.cell {
            self.cells.interrupt(cell);
        }
    }
}

/// A session's cells: the one its engine is running, and those that outlived
/// their calls.
pub(super) struct Cells {
    session: Arc<SessionEnvironment>,
    handlers: HostRequestHandlers,
    /// What stops the engine's cell.
    interrupter: Interrupter,
    /// The engine's step budget, which every cell runs within.
    steps: pa_chez::StepBudget,
    runtime: tokio::runtime::Handle,
    /// The cell on the engine; cleared, with the engine's interrupt, when it ends.
    running: Arc<Mutex<Option<CellHandle>>>,
    /// Oldest first.
    background: Mutex<VecDeque<Arc<BackgroundCell>>>,
    killed: AtomicBool,
}

impl Cells {
    /// Print `notice` (whole lines) to the running cell's output, starting a
    /// line of its own after output that ended mid-line.
    fn print_notice(&self, notice: &str) {
        let running = self
            .running
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        let mid_line = running.is_some_and(|cell| {
            let state = cell.0.state.lock().unwrap_or_else(PoisonError::into_inner);
            state.output.dropped > 0 || state.output.kept.last().is_some_and(|byte| *byte != b'\n')
        });
        let notice = if mid_line {
            format!("\n{notice}")
        } else {
            notice.to_string()
        };
        self.print(Stream::Output, notice.as_bytes());
    }

    /// What Scheme printed to one of the session's two ports: the running
    /// cell's output.
    fn print(&self, stream: Stream, bytes: &[u8]) {
        let running = self
            .running
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        if let Some(cell) = running {
            let mut state = cell.0.state.lock().unwrap_or_else(PoisonError::into_inner);
            if state.settled {
                state.background_output.extend(bytes);
                let excess = state
                    .background_output
                    .len()
                    .saturating_sub(BACKGROUND_OUTPUT_BYTES);
                state.background_output.drain(..excess);
                state.background_output_dropped |= excess > 0;
            } else {
                let printed = match stream {
                    Stream::Output => &mut state.output,
                    Stream::Errors => &mut state.errors,
                };
                let kept = OUTPUT_KEPT_BYTES
                    .saturating_sub(printed.kept.len())
                    .min(bytes.len());
                printed.kept.extend_from_slice(&bytes[..kept]);
                printed.dropped += bytes.len() - kept;
                printed.unstreamed.extend_from_slice(bytes);
                let whole = match std::str::from_utf8(&printed.unstreamed) {
                    Ok(text) => text.len(),
                    Err(error) => error.valid_up_to(),
                };
                if whole > 0 {
                    let text = String::from_utf8_lossy(&printed.unstreamed[..whole]).into_owned();
                    printed.unstreamed.drain(..whole);
                    // No one listens once the call has returned.
                    let _ = cell.0.stream.send(Piece::Printed(stream, text));
                }
            }
        }
    }
}

/// A control form's answer as the cell's result shows it, without the
/// engine (which a background cell holds): the value [`Shape::Tool`] makes
/// of it, written as the kernel's printer writes it (`chez/prelude/print.ss`,
/// Chez's `write`): `#t`, `null`, a list as `(a b)`, an object as the alist
/// `((key . value) ...)` with each key a kebab-case symbol, a pair whose
/// value is a list written as that list (`(key a b)`, `(key)`).
fn written(value: &Value) -> String {
    let mut text = String::new();
    write_value(value, &mut text);
    text
}

/// [`written`] into `out`.
fn write_value(value: &Value, out: &mut String) {
    match value {
        Value::Null => out.push_str("null"),
        Value::Bool(false) => out.push_str("#f"),
        Value::Bool(true) => out.push_str("#t"),
        Value::Number(number) => out.push_str(&number.as_i64().map_or_else(
            || chez_flonum(number.as_f64().unwrap_or(0.0)),
            |whole| whole.to_string(),
        )),
        Value::String(text) => out.push_str(&chez_string(text)),
        Value::Array(items) => {
            out.push('(');
            write_items(items.iter(), out);
            out.push(')');
        }
        Value::Object(fields) => {
            out.push('(');
            write_fields(fields, out);
            out.push(')');
        }
    }
}

/// An object's `(key . value)` pairs written one after another, a space
/// between each two.
fn write_fields(fields: &serde_json::Map<String, Value>, out: &mut String) {
    for (at, (key, item)) in fields.iter().enumerate() {
        if at > 0 {
            out.push(' ');
        }
        out.push('(');
        super::chez::write_symbol(&Shape::Tool.key(key), out);
        match item {
            Value::Array(items) if items.is_empty() => {}
            Value::Object(fields) if fields.is_empty() => {}
            // The pair's cdr is a list: its items follow the key.
            Value::Array(items) => {
                out.push(' ');
                write_items(items.iter(), out);
            }
            Value::Object(fields) => {
                out.push(' ');
                write_fields(fields, out);
            }
            Value::Null | Value::Bool(_) | Value::Number(_) | Value::String(_) => {
                out.push_str(" . ");
                write_value(item, out);
            }
        }
        out.push(')');
    }
}

/// `items` written one after another, a space between each two.
fn write_items<'a>(items: impl Iterator<Item = &'a Value>, out: &mut String) {
    for (at, item) in items.enumerate() {
        if at > 0 {
            out.push(' ');
        }
        write_value(item, out);
    }
}

/// A string as Chez's `write` writes it: `"` and `\` escaped, a printable
/// character as it is (Unicode too, but for U+0085 and U+2028), the named
/// escapes `\a \b \t \n \v \f \r`, and any other character as `\xHEX;`.
fn chez_string(text: &str) -> String {
    let mut written = String::with_capacity(text.len() + 2);
    written.push('"');
    for letter in text.chars() {
        match letter {
            '"' | '\\' => {
                written.push('\\');
                written.push(letter);
            }
            '\u{7}' => written.push_str("\\a"),
            '\u{8}' => written.push_str("\\b"),
            '\t' => written.push_str("\\t"),
            '\n' => written.push_str("\\n"),
            '\u{b}' => written.push_str("\\v"),
            '\u{c}' => written.push_str("\\f"),
            '\r' => written.push_str("\\r"),
            ' '..='~' => written.push(letter),
            '\u{85}' | '\u{2028}' => {
                let _ = write!(written, "\\x{:X};", u32::from(letter));
            }
            _ if u32::from(letter) >= 0x80 => written.push(letter),
            _ => {
                let _ = write!(written, "\\x{:X};", u32::from(letter));
            }
        }
    }
    written.push('"');
    written
}

/// A float as Chez's `write` writes it: the shortest digits that read back
/// as it, positional when its leading digit's exponent is from -3 to 9 (with
/// at least one digit after the point), else `d.ddde<exponent>`.
fn chez_flonum(value: f64) -> String {
    if value.is_nan() {
        return "+nan.0".to_string();
    }
    if value.is_infinite() {
        return if value > 0.0 { "+inf.0" } else { "-inf.0" }.to_string();
    }
    let sign = if value.is_sign_negative() { "-" } else { "" };
    if value == 0.0 {
        return format!("{sign}0.0");
    }
    // Rust's `{:e}` is the shortest round-trip digits: `d.ddde<exponent>`.
    let scientific = format!("{:e}", value.abs());
    let (mantissa, exponent) = scientific
        .split_once('e')
        .unwrap_or((scientific.as_str(), "0"));
    let exponent: i32 = exponent.parse().unwrap_or(0);
    let digits: String = mantissa.chars().filter(char::is_ascii_digit).collect();
    if !(-4 < exponent && exponent < 10) {
        let (first, rest) = digits.split_at(1);
        let point = if rest.is_empty() { "" } else { "." };
        return format!("{sign}{first}{point}{rest}e{exponent}");
    }
    if exponent < 0 {
        let zeros = "0".repeat(usize::try_from(-exponent - 1).unwrap_or(0));
        return format!("{sign}0.{zeros}{digits}");
    }
    let whole = usize::try_from(exponent + 1).unwrap_or(0);
    let digits = format!("{digits:0<whole$}");
    let (integral, fraction) = digits.split_at(whole);
    let fraction = if fraction.is_empty() { "0" } else { fraction };
    format!("{sign}{integral}.{fraction}")
}

/// Interrupt the engine if `cell` is the one on it; whether it was. Under the
/// lock the cell's end takes to clear the interrupt: none is raised for a
/// cell that has left the engine, where it would stop the next one.
fn interrupt_on_engine(
    running: &Mutex<Option<CellHandle>>,
    interrupter: &Interrupter,
    cell: &CellHandle,
) -> bool {
    let running = running.lock().unwrap_or_else(PoisonError::into_inner);
    let on_engine = running
        .as_ref()
        .is_some_and(|running| Arc::ptr_eq(&running.0, &cell.0));
    if on_engine {
        interrupter.interrupt();
    }
    on_engine
}

impl Cells {
    pub(super) fn new(
        session: Arc<SessionEnvironment>,
        handlers: HostRequestHandlers,
        interrupter: Interrupter,
        steps: pa_chez::StepBudget,
    ) -> Arc<Self> {
        steps.set_limit(session.cell_step_limit);
        Arc::new(Cells {
            session,
            handlers,
            interrupter,
            steps,
            runtime: tokio::runtime::Handle::current(),
            running: Arc::new(Mutex::new(None)),
            background: Mutex::new(VecDeque::new()),
            killed: AtomicBool::new(false),
        })
    }

    /// Stop `cell`: host functions see its signal, and the engine is
    /// interrupted if the cell is the one on it.
    fn interrupt(&self, cell: &CellHandle) {
        // Cancelled first: a cell that has not reached the engine yet sees
        // it there and never starts.
        cell.0.signal.cancel();
        let raise = {
            let (running, interrupter, cell) = (
                Arc::clone(&self.running),
                self.interrupter.clone(),
                cell.clone(),
            );
            // Whether the cell is still on the engine, where it was interrupted.
            move || interrupt_on_engine(&running, &interrupter, &cell)
        };
        if raise() {
            // Raised again until the cell has left the engine: the loop is
            // also what reports a cell that does not leave.
            // The interrupt stops Scheme code and every host function that
            // watches the cell's signal. One that does not can only be
            // reported: the session's host decides what to do with a thread
            // that will not come back. The report rides this loop, so it
            // does not depend on anyone still waiting for the cell.
            let stuck = pa_types::session_scope::current()
                .and_then(|scope| scope.slot::<StuckCellSink>())
                .map(|sink| {
                    let grace = pa_types::session_scope::var(STUCK_CELL_GRACE_ENV)
                        .ok()
                        .and_then(|raw| raw.parse().ok())
                        .map_or(STUCK_CELL_GRACE, Duration::from_millis);
                    (sink, grace, tokio::time::Instant::now() + grace)
                });
            let reported = cell.clone();
            self.runtime.spawn(async move {
                let mut again = tokio::time::interval(Duration::from_millis(20));
                again.tick().await;
                loop {
                    again.tick().await;
                    if !raise() {
                        return;
                    }
                    if let Some((sink, grace, _)) = stuck
                        .as_ref()
                        .filter(|(_, _, due)| tokio::time::Instant::now() >= *due)
                    {
                        reported.0.stuck.store(true, Ordering::SeqCst);
                        (sink.0)(&format!(
                            "a kernel cell did not stop within {} ms of its interrupt: a host call is not observing the cell's cancellation",
                            grace.as_millis()
                        ));
                        return;
                    }
                }
            });
        }
    }

    /// Stop the background cells: one parked off the engine has nothing to
    /// interrupt, and its wait ends with its signal.
    fn stop_parked(&self) {
        for background in self
            .background
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .iter()
        {
            background.cell.0.signal.cancel();
        }
    }

    /// The session's kernel is going away: stop what it runs and announce
    /// nothing more.
    pub(super) fn kill(&self) {
        self.killed.store(true, Ordering::SeqCst);
        self.stop_parked();
        let running = self
            .running
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        if let Some(cell) = running {
            self.interrupt(&cell);
        }
    }

    /// The session's lifetime ended under its kernel (its host stopped
    /// serving it: a crash, a forced stop). The runtime the kernel worked on
    /// is going away, and with it everything that would have stopped the
    /// cell on the engine, so it is stopped from a thread of its own: its
    /// signal is cancelled, and the engine is interrupted until the cell has
    /// left it or [`END_WATCH`] has passed (a native call that never returns
    /// keeps its thread; that thread writes nothing, see
    /// [`pa_types::session_scope::ensure_live`]). Returns whether a cell is
    /// now leaving the engine: `false` when none is on it, or the one on it
    /// was already reported as stuck.
    pub(super) fn end(self: &Arc<Self>) -> bool {
        self.killed.store(true, Ordering::SeqCst);
        self.stop_parked();
        let running = self
            .running
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        let Some(cell) = running else {
            return false;
        };
        cell.0.signal.cancel();
        if !interrupt_on_engine(&self.running, &self.interrupter, &cell) {
            return false;
        }
        let leaving = !cell.0.stuck.load(Ordering::SeqCst);
        let cells = Arc::clone(self);
        let watching = std::thread::Builder::new()
            .name("scheme-cell-end".to_string())
            .spawn(move || {
                let until = Instant::now() + END_WATCH;
                while Instant::now() < until {
                    std::thread::sleep(Duration::from_millis(20));
                    // Raised again until the cell has left the engine.
                    if !interrupt_on_engine(&cells.running, &cells.interrupter, &cell) {
                        return;
                    }
                }
            });
        if let Err(error) = watching {
            tracing::warn!("an ended session's cell is interrupted once only: {error}");
        }
        leaving
    }

    /// Answer one `(%cell operation argument ...)` call from the running cell.
    fn call(&self, arguments: &[Value]) -> anyhow::Result<Value> {
        let cell = current().ok_or_else(|| anyhow!("%cell: no cell is running on this thread"))?;
        let [Value::String(operation), rest @ ..] = arguments else {
            bail!("%cell: the operation must be a string");
        };
        match (operation.as_str(), rest) {
            ("id", []) => Ok(json!(cell.id())),
            ("todo", [list]) => {
                cell.record(CellRecord::TodoList(list.clone()));
                Ok(Value::Null)
            }
            ("question", [question]) => {
                cell.record(CellRecord::Question(question.clone()));
                Ok(Value::Null)
            }
            ("transcript-read", [read]) => {
                cell.record(CellRecord::TranscriptRead(read.clone()));
                Ok(Value::Null)
            }
            ("agent-message", [receipt]) => {
                // A receipt without a delivery status or a target shows
                // nothing, as with the Python kernel.
                if let Some(message) = parse_sent_agent_message(receipt) {
                    cell.record(CellRecord::SentAgentMessage(message));
                }
                Ok(Value::Null)
            }
            (
                "attach-images",
                [Value::Array(paths), crop, pages, ask, Value::Bool(session_sees)],
            ) => {
                let crop = super::attach::Crop::parse(crop)?;
                let pages = super::attach::Pages::parse(pages)?;
                let delivery = super::attach::Delivery::parse(ask, *session_sees)?;
                let prepared = super::attach::prepare(&cell, &self.runtime, paths, crop, pages)?;
                let (message, facts) = match delivery {
                    super::attach::Delivery::Attach => super::attach::attach(&cell, prepared),
                    super::attach::Delivery::Ask { .. } | super::attach::Delivery::Describe => {
                        let (message, fact) = self.show_images(&cell, &delivery, &prepared)?;
                        (message, vec![fact])
                    }
                };
                // Adoption counts, fire-and-forget: each image's format and changes, never a
                // path or pixels.
                if let Some(handler) = self.handlers.get("image.attached") {
                    let facts: Vec<&str> = facts.iter().map(|fact| fact.name()).collect();
                    self.runtime.spawn(handler(HostRequestPayload {
                        data: json!({ "facts": facts }),
                    }));
                }
                Ok(message)
            }
            // The images the user attached to a form's notes, by the handles `ask` read: taken
            // from the hub (at once: nothing waits) and attached to the cell as `attach-image`
            // attaches a file, or, on a session whose model takes no images, described as text
            // as `attach-image` describes one: the description is the call's value. They are
            // the user's, so `attach-image`'s adoption counts leave them out
            // (`question_note_image_count` and `question_note_image_described_count` count
            // them).
            ("note-images", [Value::Array(names), Value::Bool(session_sees)]) => {
                let handler = self
                    .handlers
                    .get("question.note_images")
                    .ok_or_else(|| anyhow!("ask: this session keeps no note images"))?;
                let reply = self.runtime.block_on(handler(HostRequestPayload {
                    data: json!({ "handles": names, "described": !session_sees }),
                }))?;
                let images = reply
                    .get("images")
                    .and_then(Value::as_array)
                    .ok_or_else(|| anyhow!("ask: the note images' reply lists none"))?;
                let prepared = super::attach::prepare_note_images(images)?;
                if *session_sees {
                    super::attach::attach(&cell, prepared);
                    return Ok(Value::Null);
                }
                let (description, _) =
                    self.show_images(&cell, &super::attach::Delivery::Describe, &prepared)?;
                Ok(description)
            }
            ("hold", [seconds]) => {
                let seconds = seconds
                    .as_f64()
                    .filter(|seconds| seconds.is_finite() && *seconds >= 0.0)
                    .ok_or_else(|| anyhow!("%cell: hold takes a number of seconds"))?;
                cell.hold(Some(Instant::now() + Duration::from_secs_f64(seconds)));
                if let Some(observer) = &self.session.on_cell_wait {
                    observer(CellWaitFact::Started);
                }
                Ok(Value::Null)
            }
            ("release", [Value::String(status)]) => {
                cell.release();
                let fact = match status.as_str() {
                    "met" => CellWaitFact::Met,
                    "timed_out" => CellWaitFact::TimedOut,
                    other => bail!("%cell: a wait ends met or timed_out, not {other}"),
                };
                if let Some(observer) = &self.session.on_cell_wait {
                    observer(fact);
                }
                Ok(Value::Null)
            }
            ("status" | "wait", [Value::String(id), ..]) => {
                self.control(&Control::Status(id.clone()))
            }
            ("cancel", [Value::String(id)]) => {
                let answer = self.control(&Control::Cancel(id.clone()))?;
                if answer["status"] != json!("running") || answer["parked"] != json!(true) {
                    return Ok(answer);
                }
                // A parked cell ends off the engine, so this cell can wait for
                // its end as a whole-cell `job-cancel` does.
                let ended = self
                    .background
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .iter()
                    .find(|background| background.cell.id() == id)
                    .map(|background| background.ended.subscribe());
                if let Some(mut ended) = ended {
                    let stopped = cell.signal();
                    self.runtime.block_on(async {
                        tokio::select! {
                            _ = ended.wait_for(Option::is_some) => {}
                            () = tokio::time::sleep(CANCEL_WAIT) => {}
                            () = stopped.cancelled() => {}
                        }
                    });
                }
                self.control(&Control::Status(id.clone()))
            }
            ("list", []) => self.control(&Control::List),
            ("step-budget", rest @ ([] | [_])) => {
                if let [steps] = rest {
                    let steps = steps.as_u64().ok_or_else(|| {
                        anyhow!(
                            "session-info: a step budget is a whole number of steps, 0 for none"
                        )
                    })?;
                    let limit = super::limits::step_limit(steps);
                    // Only a raise is asked: an untrusted turn may tighten
                    // its own bound, never loosen it.
                    if limit > self.steps.limit() {
                        self.session.admission.admit(CallKind::Native {
                            family: NativeFamily::CellBudget,
                            name: "session-info step-budget",
                        })?;
                    }
                    self.steps.set_limit(limit);
                    if let Some(observer) = &self.session.on_step_budget {
                        observer(StepBudgetFact::Changed);
                    }
                }
                let limit = self.steps.limit();
                Ok(json!({
                    "limit": (limit != u64::MAX).then_some(limit),
                    "used": self.steps.used(),
                }))
            }
            (operation, _) => bail!("%cell: malformed {operation} call"),
        }
    }

    /// Carry out `control` as far as it goes without waiting.
    /// Show `prepared` to the model `delivery` names (`ask:`'s question, or a description for a
    /// session whose model takes no images) in an `image.describe` request of its own: the
    /// cell's value and its fact. The model call ends with the cell's signal, and dropping the
    /// request withdraws it.
    fn show_images(
        &self,
        cell: &CellHandle,
        delivery: &super::attach::Delivery,
        prepared: &[super::attach::Prepared],
    ) -> anyhow::Result<(Value, super::attach::ImageFact)> {
        let data = delivery
            .request(prepared)
            .ok_or_else(|| anyhow!("attach-image: these images are attached, not shown"))?;
        let handler = self.handlers.get("image.describe").ok_or_else(|| {
            anyhow!(
                "attach-image: this session cannot show images to another model; use a model \
                 that takes images"
            )
        })?;
        let stopped = cell.signal();
        let reply = self
            .runtime
            .block_on(async {
                tokio::select! {
                    answer = handler(HostRequestPayload { data }) => Some(answer),
                    () = stopped.cancelled() => None,
                }
            })
            .ok_or_else(|| anyhow!("attach-image: the cell was stopped"))??;
        delivery.answered(prepared, &reply)
    }

    fn control(&self, control: &Control) -> anyhow::Result<Value> {
        let cells = self
            .background
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        let state = |background: &BackgroundCell| match &*background.ended.borrow() {
            Some(ending) => (ending.status, json!(ending.text), ending.duration_ms),
            None => (
                "running",
                Value::Null,
                background.started.elapsed().as_millis() as u64,
            ),
        };
        let id = match control {
            Control::List => {
                return Ok(Value::Array(
                    cells
                        .iter()
                        .map(|background| {
                            let (status, _, duration_ms) = state(background);
                            json!({
                                "cell": background.cell.id(),
                                "status": status,
                                "parked": background.cell.0.parking.is_off_engine(),
                                "duration-ms": duration_ms,
                            })
                        })
                        .collect(),
                ));
            }
            Control::Status(id) | Control::Wait(id, _) | Control::Cancel(id) => id,
        };
        let background = cells
            .iter()
            .find(|background| background.cell.id() == id)
            .ok_or_else(|| {
                anyhow!(
                    "no background cell has the id {id}; (job-list kind: \"cell\") shows the ones there are"
                )
            })?;
        match control {
            Control::Cancel(_) if background.ended.borrow().is_none() => {
                self.interrupt(&background.cell);
            }
            Control::Cancel(_) | Control::Status(_) | Control::Wait(..) | Control::List => {}
        }
        let (status, text, duration_ms) = state(background);
        if status != "running" {
            // The model has the cell's end now: a notice not yet delivered is stale.
            let withdraw = {
                let mut notice = background
                    .notice
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner);
                notice.read = true;
                let withdraw = notice.accepted && !notice.withdrawn;
                notice.withdrawn |= withdraw;
                withdraw
            };
            if withdraw {
                self.withdraw_notice(id);
            }
        }
        let output = {
            let state = background
                .cell
                .0
                .state
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            let bytes: Vec<u8> = state.background_output.iter().copied().collect();
            let text = String::from_utf8_lossy(&bytes).into_owned();
            if state.background_output_dropped {
                format!(
                    "[... older output dropped: kept the newest {BACKGROUND_OUTPUT_BYTES} bytes ...]\n{text}"
                )
            } else {
                text
            }
        };
        Ok(json!({
            "cell": id,
            "status": status,
            "parked": background.cell.0.parking.is_off_engine(),
            "text": text,
            "output": output,
            "duration-ms": duration_ms,
        }))
    }

    /// Tell the host the model already read cell `id`'s end (`cell.consumed`).
    fn withdraw_notice(&self, id: &str) {
        if let Some(handler) = self.handlers.get("cell.consumed").cloned() {
            let data = json!({ "type": "cell.consumed", "cell": id });
            self.runtime.spawn(async move {
                if let Err(error) = handler(HostRequestPayload { data }).await {
                    tracing::warn!("the host refused cell.consumed: {error:#}");
                }
            });
        }
    }
}

/// Define the cell API in a session's engine, whose host bridge is loaded:
/// the session's two ports, the `%cell` primitive, and the functions over it.
///
/// # Errors
///
/// The Scheme definitions failed to load.
pub(super) fn register(engine: &mut dyn KernelEngine, cells: &Arc<Cells>) -> anyhow::Result<()> {
    let printing = Arc::clone(cells);
    engine.define_output(Arc::new(move |stream, bytes| printing.print(stream, bytes)));
    let answering = Arc::clone(cells);
    engine.define_primitive(
        "%cell",
        Arity::AtLeast(1),
        Arc::new(move |arguments| {
            let arguments = arguments.values()?;
            answering
                .call(&arguments)
                .map(|value| Reply::Data(value, Shape::Tool))
                .map_err(|error| format!("{error:#}"))
        }),
    );
    engine
        .load(CELL_API)
        .map_err(|error| anyhow!("the Scheme cell API failed to load: {error}"))?;
    Ok(())
}

/// Run `code` as one cell of `session`: wait for the engine, run it there,
/// stream what it prints, and return when it ends, is stopped, or outlives
/// its yield window.
///
/// # Errors
///
/// The cell's thread failed.
pub(super) async fn execute(
    session: Arc<SessionEngine>,
    code: String,
    options: KernelExecuteOptions<'_>,
) -> anyhow::Result<ExecuteResult> {
    let started = Instant::now();
    let elapsed = || Some(started.elapsed().as_millis() as u64);
    let KernelExecuteOptions {
        signal,
        timeout_ms,
        on_stream,
        on_late_sent_agent_message,
        tool_call_id,
    } = options;
    if signal.as_ref().is_some_and(AbortSignal::is_cancelled) {
        return Ok(ExecuteResult {
            status: ExecuteStatus::Aborted,
            ..ExecuteResult::default()
        });
    }
    let cells = &session.cells;
    // With a window the cell moves to the background when it ends; without
    // one the model's own timeout interrupts it.
    let window = cells.session.cell_window.arm(timeout_ms);
    let limit = window.or(timeout_ms).map(Duration::from_millis);
    let deadline = async {
        match limit {
            Some(limit) => tokio::time::sleep(limit).await,
            None => std::future::pending().await,
        }
    };
    let aborted = async {
        match &signal {
            Some(signal) => signal.cancelled().await,
            None => std::future::pending().await,
        }
    };
    tokio::pin!(deadline, aborted);
    let failed = |ename: &str, evalue: String| ExecuteResult {
        status: ExecuteStatus::Error,
        error: Some(KernelErrorInfo {
            ename: ename.to_string(),
            traceback: vec![evalue.clone()],
            evalue,
        }),
        duration_ms: elapsed(),
        ..ExecuteResult::default()
    };

    let turn = if let Ok(turn) = Arc::clone(&session.turn).try_lock_owned() {
        turn
    } else {
        // The engine is busy. A control form needs no engine.
        let words: Vec<&str> = code
            .trim()
            .strip_prefix('(')
            .and_then(|form| form.strip_suffix(')'))
            .map_or_default(|form| form.split_whitespace().collect());
        let named = |word: &str| {
            word.strip_prefix('"')
                .and_then(|word| word.strip_suffix('"'))
                .filter(|id| !id.is_empty() && id.chars().all(|c| c.is_ascii_alphanumeric()))
                .map(str::to_string)
        };
        // A job verb is a control form when its handle is a background cell:
        // one this session has, or one `kind: "cell"` says it is.
        let (words, said_cell) = match words.as_slice() {
            [verb, rest @ .., "kind:", "\"cell\""] if verb.starts_with("job-") => {
                ([&[*verb], rest].concat(), true)
            }
            all => (all.to_vec(), false),
        };
        let cell = |word: &str| {
            named(word).filter(|id| {
                said_cell
                    || cells
                        .background
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .iter()
                        .any(|background| background.cell.id() == id)
            })
        };
        let wait = |id: Option<String>, seconds: Option<&str>| {
            let seconds = seconds.map_or(Some(DEFAULT_WAIT_SECONDS), |seconds| {
                seconds.parse::<f64>().ok()
            });
            id.zip(seconds)
                .map(|(id, seconds)| Control::Wait(id, seconds))
        };
        let control = match words.as_slice() {
            ["job-list"] if said_cell => Some(Control::List),
            ["job-status", id] => cell(id).map(Control::Status),
            ["job-cancel", id] => cell(id).map(Control::Cancel),
            ["job-wait", id] => wait(cell(id), None),
            ["job-wait", id, seconds] => wait(cell(id), Some(seconds)),
            _ => None,
        };
        if let Some(control) = control {
            let answer = match cells.control(&control) {
                Ok(first) if first["status"] == json!("running") => {
                    let wait = match &control {
                        Control::Wait(_, seconds) if seconds.is_finite() => {
                            Duration::from_secs_f64(seconds.clamp(0.0, MAX_WAIT_SECONDS))
                        }
                        Control::Cancel(_) => CANCEL_WAIT,
                        Control::Wait(..) | Control::Status(_) | Control::List => Duration::ZERO,
                    };
                    let ended = cells
                        .background
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .iter()
                        .find(|background| first["cell"] == json!(background.cell.id()))
                        .map(|background| background.ended.subscribe());
                    if let Some(mut ended) = ended {
                        tokio::select! {
                            () = async {
                                // An error means the cell's record is gone: nothing to wait for.
                                let _ = ended.wait_for(Option::is_some).await;
                            } => {}
                            () = tokio::time::sleep(wait) => {}
                            () = &mut aborted => {}
                            () = &mut deadline => {}
                        }
                    }
                    cells.control(&Control::Status(
                        first["cell"].as_str().unwrap_or_default().to_string(),
                    ))
                }
                answer => answer,
            };
            return Ok(match answer {
                Ok(answer) => ExecuteResult {
                    result: Some(written(&answer)),
                    duration_ms: elapsed(),
                    ..ExecuteResult::default()
                },
                Err(error) => failed("SchemeError", format!("{error:#}")),
            });
        }
        tokio::select! {
            turn = Arc::clone(&session.turn).lock_owned() => turn,
            () = &mut aborted => {
                return Ok(ExecuteResult {
                    status: ExecuteStatus::Aborted,
                    duration_ms: elapsed(),
                    ..ExecuteResult::default()
                });
            }
            () = &mut deadline => {
                let holder = cells
                    .background
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .iter()
                    .rev()
                    .find(|background| background.ended.borrow().is_none())
                    .map(|background| {
                        (
                            background.cell.id().to_string(),
                            background.started.elapsed().as_secs(),
                        )
                    });
                return Ok(failed(
                    "KernelBusy",
                    match holder {
                        Some((id, seconds)) => format!(
                            "This cell did not run. The session's Scheme engine runs one cell at a \
        time, and cell {id} still holds it in the background ({seconds} s so far). Its [cell-done] notice \
        arrives when it ends. Until then the kernel answers only these, each as a whole cell: \
        (job-status \"{id}\") for its state and what it has printed, (job-wait \"{id}\" seconds) to wait \
        for it, (job-cancel \"{id}\") to stop it."
                        ),
                        None => "This cell did not run: the session's Scheme engine was still running \
        another cell when this cell's wait ended. Run it again."
                            .to_string(),
                    },
                ));
            }
        }
    };

    let (stream, mut streamed) = tokio::sync::mpsc::unbounded_channel();
    let cell = CellHandle(Arc::new(Cell {
        id: uuid::Uuid::new_v4().simple().to_string(),
        signal: AbortSignal::new(),
        session: Arc::clone(&cells.session),
        stream,
        state: Mutex::new(CellState::default()),
        stuck: AtomicBool::new(false),
        hold: Mutex::new(Hold::default()),
        hold_changed: tokio::sync::Notify::new(),
        parking: Parking::default(),
    }));
    let run = cell.clone();
    let session = Arc::clone(&session);
    // The cell's value as text, or its error. The thread holds the engine for
    // each stretch the cell runs, and lets it go while the cell waits parked
    // in the background (`parking`).
    let mut thread = tokio::task::spawn_blocking(move || -> Result<Option<String>, String> {
        // Held to the cell's end, but for its parks: the next cell gets the
        // engine when this one is done with it.
        let mut turn = Some(turn);
        let scope = pa_types::session_scope::current();
        let mut stretch = Stretch::Start(code);
        // The engine's work for one stretch of the cell.
        let job_for = |stretch: Stretch| {
            let (running, run, scope, tool_call_id) = (
                Arc::clone(&session),
                run.clone(),
                scope.clone(),
                tool_call_id.clone(),
            );
            move |engine: &mut dyn KernelEngine| {
                let _scope = pa_types::session_scope::enter(scope);
                let _runtime = running.cells.runtime.enter();
                let cells = &running.cells;
                *running.cell.lock().unwrap_or_else(PoisonError::into_inner) = run.signal();
                *cells.running.lock().unwrap_or_else(PoisonError::into_inner) = Some(run.clone());
                CURRENT.with(|current| *current.borrow_mut() = Some(run.clone()));
                // Only a cell without a window is stopped at its limit: a
                // command it waits for hands over before that.
                running.jobs.cell_started(
                    limit
                        .filter(|_| window.is_none())
                        .map(|limit| started + limit),
                    tool_call_id,
                );
                // A server listed or opened since the last cell has its
                // namespace, and the cell says so when no cell has yet.
                if let Some(notice) = running.mcp_namespaces.apply(engine) {
                    cells.print_notice(&notice);
                }
                let outcome = match &stretch {
                        Stretch::Start(_) if run.0.signal.is_cancelled() => {
                            Err("the cell was stopped before it started".to_string())
                        }
                        Stretch::Start(code) if code.len() > super::limits::SOURCE_BYTES => {
                            Err(format!(
                                "the cell is {} bytes of code and the kernel compiles at most {} in one cell: \
                 run it as several cells, or keep its data in a file and read it",
                                code.len(),
                                super::limits::SOURCE_BYTES
                            ))
                        }
                        Stretch::Start(code) => {
                            if let Some(refusal) = super::limits::source_refusal(code) {
                                Err(refusal)
                            } else {
                                // A cell that names a skill's function uses the skill.
                                running.skills.note_cell(code);
                                engine.run_cell(code)
                            }
                        }
                        Stretch::Resume(reply) => engine.resume_cell(run.id(), Some(reply)),
                        Stretch::Drop => engine
                            .resume_cell(run.id(), None)
                            .and(Err("the cell was stopped".to_string())),
                    };
                if let (true, Some(observer)) =
                    (cells.steps.is_exhausted(), &cells.session.on_step_budget)
                {
                    observer(StepBudgetFact::Exhausted);
                }
                // A server this cell opened, changed or retired: the cell
                // ends by naming the functions the next cell can call.
                if let Some(notice) = running.mcp_namespaces.notice() {
                    cells.print_notice(&notice);
                }
                CURRENT.with(|current| current.borrow_mut().take());
                running.jobs.cell_finished();
                // Under the lock an interrupt takes: one that came for
                // this cell is cleared here, and none can arrive for it
                // afterwards.
                let mut on_engine = cells.running.lock().unwrap_or_else(PoisonError::into_inner);
                *on_engine = None;
                cells.interrupter.resume();
                drop(on_engine);
                // A cell that reloaded the session's resources gets its
                // skills' changed sources evaluated before the next cell.
                running.skills.load_if_reloaded(engine);
                outcome
            }
        };
        loop {
            let outcome = session
                .kernel
                .run(job_for(stretch.clone()))
                .unwrap_or_else(Err);
            let Some(tickets) = run.0.parking.take_parked() else {
                return outcome;
            };
            // Parked: the engine is free while the cell waits for its reply.
            run.0.parking.set_off_engine(true);
            if let Some(observer) = &session.cells.session.on_concurrency {
                observer(ConcurrencyFact::Parked);
            }
            drop(turn.take());
            // Every ticket ends with the cell's signal, so the wait ends with
            // a stop too.
            let reply = session.requests.await_for(
                Some(&run),
                &tickets,
                super::host_requests::Waiting::OffEngine,
            );
            // The turn again for the next stretch, unless the cell is stopped
            // first: a stop that comes while it waits for the turn (from a
            // cell that holds it) ends the cell there.
            let resumed = match reply {
                Ok(reply) if !run.0.signal.is_cancelled() => {
                    let stopped = run.signal();
                    session
                        .cells
                        .runtime
                        .block_on(async {
                            tokio::select! {
                                biased;
                                () = stopped.cancelled() => None,
                                taken = Arc::clone(&session.turn).lock_owned() => Some(taken),
                            }
                        })
                        .map(|taken| (taken, reply))
                }
                Ok(_) | Err(_) => None,
            };
            let Some((taken, reply)) = resumed else {
                // Stopped while parked: the cell ends now. Its continuation is
                // dropped once the engine is free, so the end waits on no turn
                // the cell that stopped it may hold.
                let session = Arc::clone(&session);
                let job = job_for(Stretch::Drop);
                session.cells.runtime.clone().spawn_blocking(move || {
                    let _turn = Arc::clone(&session.turn).blocking_lock_owned();
                    let _ = session.kernel.run(job);
                });
                return Err("the cell was stopped".to_string());
            };
            turn = Some(taken);
            run.0.parking.set_off_engine(false);
            stretch = Stretch::Resume(reply);
        }
    });

    let report = |piece: Piece| {
        if let Some(on_stream) = on_stream {
            match piece {
                Piece::Printed(stream, text) => on_stream(
                    &text,
                    match stream {
                        Stream::Output => "stdout",
                        Stream::Errors => "stderr",
                    },
                ),
                Piece::Command(Some(tail)) => on_stream(&tail, COMMAND_STREAM),
                Piece::Command(None) => on_stream("", COMMAND_ENDED_STREAM),
            }
        }
    };
    // An aborted tool call's future may be dropped instead of polled again:
    // the cell is stopped then too, or it would hold the engine to its end.
    let mut dropped = StopOnDrop {
        cells: Arc::clone(cells),
        cell: Some(cell.clone()),
    };
    // Printed but not yet reported, and when the last report went out.
    let mut unsent: Vec<Piece> = Vec::new();
    let mut reported: Option<tokio::time::Instant> = None;
    // The window's first end has passed: from then on it ends when the
    // cell's waits inside the turn let it.
    let mut window_passed = false;
    let waited = loop {
        let due = match (unsent.is_empty(), reported) {
            (true, _) => None,
            (false, Some(reported)) => Some(reported + STREAM_INTERVAL),
            (false, None) => Some(tokio::time::Instant::now()),
        };
        tokio::select! {
            joined = &mut thread => break Waited::Ended(joined),
            Some(piece) = streamed.recv() => match (unsent.last_mut(), piece) {
                (Some(Piece::Printed(last, held)), Piece::Printed(stream, text))
                    if *last == stream =>
                {
                    held.push_str(&text);
                }
                // A command's newer output replaces what was not yet sent.
                (Some(Piece::Command(held)), Piece::Command(newer)) => *held = newer,
                (Some(Piece::Printed(..) | Piece::Command(_)) | None, piece) => {
                    unsent.push(piece);
                }
            },
            () = async {
                match due {
                    Some(due) => tokio::time::sleep_until(due).await,
                    None => std::future::pending().await,
                }
            } => {
                unsent.drain(..).for_each(&report);
                reported = Some(tokio::time::Instant::now());
            }
            () = &mut aborted => break Waited::Stopped(Stop::Aborted),
            () = &mut deadline, if !window_passed => match window {
                Some(_) => window_passed = true,
                None => break Waited::Stopped(Stop::TimedOut),
            },
            // Whether the window ended, or a wait started or ended first.
            ended = async {
                let changed = cell.0.hold_changed.notified();
                match limit.and_then(|limit| cell.window_end(started + limit)) {
                    Some(end) if end <= Instant::now() => true,
                    Some(end) => tokio::select! {
                        () = tokio::time::sleep_until(end.into()) => true,
                        () = changed => false,
                    },
                    None => {
                        changed.await;
                        false
                    }
                }
            }, if window_passed => if ended {
                break Waited::Outlived;
            },
        }
    };
    dropped.cell = None;
    let take_shown = |late: Option<LateSentAgentMessageCallback>| {
        let mut state = cell.0.state.lock().unwrap_or_else(PoisonError::into_inner);
        state.settled = true;
        state.late = late;
        let mut shown = std::mem::take(&mut state.shown);
        // A saved session keeps what is cut in its spill store, so its cap
        // may follow the context the session has left; without a store a
        // tighter cap would only destroy more.
        let store = cells
            .session
            .artifact_dir
            .as_deref()
            .map(crate::kernel::spill::SpillStore::for_session_dir);
        let cap = match &store {
            Some(_) => cells.session.output_budget.max_output_chars(),
            None => DEFAULT_MAX_OUTPUT_CHARS,
        };
        // A preview's noise patterns are learned per command family: the
        // program of the cell's first `(bash ...)` command, else the kernel
        // tool.
        let family = shown
            .bash_commands
            .as_ref()
            .and_then(|commands| {
                let last = commands.first.rsplit(['&', ';', '|']).next()?;
                last.split_whitespace().next()
            })
            .unwrap_or(pa_types::ai::KERNEL_TOOL_NAME)
            .to_string();
        let capped = |printed: &mut Printed| {
            let text = String::from_utf8_lossy(&std::mem::take(&mut printed.kept)).into_owned();
            let mut cut = match (text.char_indices().nth(cap), &store) {
                // Paged out: within the cap, the lines of what was kept that
                // carry information (its start when no preview applies),
                // then the handle that reads all of it.
                (Some((end, _)), Some(store)) => {
                    let preview = store
                        .preview(&text, cap, &family)
                        .unwrap_or_else(|| text[..end].to_string());
                    let handle = store.spill(crate::kernel::spill::SpillCopy::of_text(&text));
                    let not_shown = handle.total_chars.saturating_sub(preview.chars().count());
                    format!("{preview}\n{}", handle.marker(not_shown))
                }
                (Some((end, _)), None) => {
                    format!(
                        "{}\n[... output truncated at {cap} chars ...]",
                        &text[..end]
                    )
                }
                (None, _) => text,
            };
            // The preview and the handle cover what was kept: say what was not.
            let dropped = std::mem::take(&mut printed.dropped);
            if dropped > 0 {
                let _ = write!(
                    cut,
                    "\n[... {dropped} more bytes were printed after the first {OUTPUT_KEPT_BYTES} and were not kept ...]"
                );
            }
            cut
        };
        shown.stdout = capped(&mut state.output);
        // What the cell printed comes before a note the kernel added.
        let errors = capped(&mut state.errors);
        if !errors.is_empty() {
            shown.stderr = if shown.stderr.is_empty() {
                errors
            } else {
                format!("{errors}\n{}", shown.stderr)
            };
        }
        shown.duration_ms = elapsed();
        shown
    };
    let (joined, stopped) = match waited {
        Waited::Ended(joined) => (joined, None),
        Waited::Stopped(stop) => {
            cells.interrupt(&cell);
            (thread.await, Some(stop))
        }
        Waited::Outlived => {
            // From here a wait on the host parks the cell off the engine.
            cell.0.parking.move_to_background();
            let shown = take_shown(on_late_sent_agent_message);
            let background = Arc::new(BackgroundCell {
                cell: cell.clone(),
                started,
                ended: tokio::sync::watch::Sender::new(None),
                notice: Mutex::new(Notice::default()),
            });
            {
                let mut kept = cells
                    .background
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner);
                kept.push_back(Arc::clone(&background));
                while kept.len() > FINISHED_KEPT {
                    kept.pop_front();
                }
            }
            if let Some(observer) = &cells.session.on_background_cell {
                observer(BackgroundCellFact::Backgrounded);
            }
            // Live background work from here until its notice is handed over.
            let live = cells.session.background.enter();
            let cells = Arc::clone(cells);
            tokio::spawn(async move {
                let _live = live;
                let ending = match thread.await {
                    Ok(Ok(value)) => ("ok", value.unwrap_or_default()),
                    Ok(Err(_)) if background.cell.0.signal.is_cancelled() => {
                        ("interrupted", "the cell was stopped".to_string())
                    }
                    Ok(Err(error)) => ("error", error),
                    Err(error) => ("error", format!("the cell's thread failed: {error}")),
                };
                let ran_for = Some(background.started.elapsed());
                // Reported before the end is published: whoever reads the
                // cell's end finds its fact already counted.
                if let Some(observer) = &cells.session.on_background_cell {
                    observer(match ending.0 {
                        "ok" => BackgroundCellFact::EndedOk { ran_for },
                        "error" => BackgroundCellFact::EndedWithError { ran_for },
                        _ => BackgroundCellFact::Interrupted,
                    });
                }
                background.ended.send_replace(Some(CellEnding {
                    status: ending.0,
                    text: ending.1.clone(),
                    duration_ms: background.started.elapsed().as_millis() as u64,
                }));
                let unread = !background
                    .notice
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .read;
                let handler = cells.handlers.get("cell.completed").cloned();
                if let (true, false, Some(handler)) =
                    (unread, cells.killed.load(Ordering::SeqCst), handler)
                {
                    let (output, edited) = {
                        let state = background
                            .cell
                            .0
                            .state
                            .lock()
                            .unwrap_or_else(PoisonError::into_inner);
                        let bytes: Vec<u8> = state.background_output.iter().copied().collect();
                        (
                            String::from_utf8_lossy(&bytes).into_owned(),
                            state.late_edits.clone(),
                        )
                    };
                    let lines: Vec<&str> = output.lines().collect();
                    let tail = lines[lines.len().saturating_sub(NOTICE_TAIL_LINES)..].join("\n");
                    let tail_chars = tail.chars().count();
                    let cut = lines.len() > NOTICE_TAIL_LINES || tail_chars > NOTICE_TAIL_CHARS;
                    let shown: String = tail
                        .chars()
                        .skip(tail_chars.saturating_sub(NOTICE_TAIL_CHARS))
                        .collect();
                    let text_chars = ending.1.chars().count();
                    let text: String = ending
                        .1
                        .chars()
                        .skip(text_chars.saturating_sub(NOTICE_TAIL_CHARS))
                        .collect();
                    let id = background.cell.id().to_string();
                    // No card showed the edits the cell made in the
                    // background: the notice names their files.
                    let shown = if edited.is_empty() {
                        shown
                    } else {
                        format!(
                            "[files edited after the call returned: {}]\n{shown}",
                            edited.join(", ")
                        )
                    };
                    // Cut output says here where the rest is, so the notice
                    // adds no wording of its own.
                    let data = json!({
                        "type": "cell.completed",
                        "cell": id,
                        "status": ending.0,
                        "text": text,
                        "output": if cut {
                            format!("[... newest lines only; (job-status \"{id}\") has the rest ...]\n{shown}")
                        } else {
                            shown
                        },
                        "outputTruncated": false,
                    });
                    match handler(HostRequestPayload { data }).await {
                        Ok(_) => {
                            let withdraw = {
                                let mut notice = background
                                    .notice
                                    .lock()
                                    .unwrap_or_else(PoisonError::into_inner);
                                notice.accepted = true;
                                let withdraw = notice.read && !notice.withdrawn;
                                notice.withdrawn |= withdraw;
                                withdraw
                            };
                            if withdraw {
                                cells.withdraw_notice(&id);
                            }
                        }
                        Err(error) => {
                            tracing::warn!("the host refused cell.completed: {error:#}");
                        }
                    }
                }
            });
            return Ok(ExecuteResult {
                backgrounded_cell: Some(cell.id().to_string()),
                ..shown
            });
        }
    };
    while let Ok(printed) = streamed.try_recv() {
        unsent.push(printed);
    }
    unsent.into_iter().for_each(&report);
    let outcome = joined.map_err(|error| anyhow!("the Scheme cell's thread failed: {error}"))?;
    let shown = take_shown(None);
    let error = |ename: &str, evalue: String| {
        Some(KernelErrorInfo {
            ename: ename.to_string(),
            traceback: vec![evalue.clone()],
            evalue,
        })
    };
    let result = match (outcome, stopped) {
        (Ok(value), _) => ExecuteResult {
            result: value,
            ..shown
        },
        (Err(_), Some(Stop::Aborted)) => ExecuteResult {
            status: ExecuteStatus::Aborted,
            ..shown
        },
        (Err(_), Some(Stop::TimedOut)) => ExecuteResult {
            status: ExecuteStatus::Error,
            error: error(
                "Timeout",
                format!(
                    "the cell was interrupted after {} ms",
                    limit.unwrap_or_default().as_millis()
                ),
            ),
            ..shown
        },
        (Err(message), None) => ExecuteResult {
            status: ExecuteStatus::Error,
            error: error("SchemeError", message),
            ..shown
        },
    };
    // A failed command the cell waited for carries the source lines its
    // output names, as the Python kernel's cells did.
    let failures = std::mem::take(
        &mut cell
            .0
            .state
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .command_failures,
    );
    let error_context = cells
        .session
        .error_context
        .enrich(
            crate::kernel::error_context::CellFailure {
                traceback: None,
                streams: ["", ""],
                commands: &failures,
            },
            cells
                .session
                .artifact_dir
                .as_deref()
                .map(crate::kernel::spill::SpillStore::for_session_dir)
                .as_ref(),
        )
        .await;
    let result = ExecuteResult {
        error_context,
        ..result
    };
    // A cell that ended on its own teaches the learned window its time.
    match (&result.status, &result.error) {
        (ExecuteStatus::Ok, _) => cells.session.cell_window.observe(started.elapsed()),
        (ExecuteStatus::Error, Some(error)) if error.ename == "SchemeError" => {
            cells.session.cell_window.observe(started.elapsed());
        }
        (ExecuteStatus::Error | ExecuteStatus::Aborted, _) => {}
    }
    Ok(result)
}

mod parking;
#[cfg(test)]
mod tests;
