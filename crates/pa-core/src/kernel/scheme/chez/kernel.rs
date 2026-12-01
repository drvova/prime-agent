//! The kernel on Chez: a session's sandbox with the compatibility prelude
//! and `kernel.ss`, the kernel's primitives bound through one host function,
//! and its Scheme sources loaded through the cell protocol.
//!
//! A session owns one long-lived thread ([`ChezKernel`]): it builds the
//! kernel and then runs every cell, so Chez's per-thread state (its thread
//! context and parameters) is made once per session. The thread is active
//! for Scheme only while it runs a job, and Chez deactivates it for every
//! host call, so a cell that waits in the host never stalls another
//! thread's collection. It enters the session's scope and runtime once, and
//! ends when the session's kernel is dropped, with the sandbox (whose drop
//! frees what the session's definitions held).
//!
//! What stops a cell is the session's token slot ([`Interrupter`]): a run
//! takes the token in the slot, and the run's end leaves a fresh one, so an
//! interrupt raised for a cell before its run started still stops it, and
//! one raised after it left stops nothing. A cell stops at its next timer
//! slice; a primitive that blocks watches the cell's signal.
//!
//! Building a sandbox with the prelude and `kernel.ss` takes about half a
//! second, so the process keeps spares built ahead ([`prewarm`]): the
//! session-specific part (the primitives, the kernel's sources) is built by
//! each session on its own thread.

use std::collections::{HashMap, HashSet};
use std::fmt::Write as _;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex, PoisonError, RwLock};

use anyhow::anyhow;
use pa_chez::{Activation, CancelToken, CellOutcome, HostFunction};
use serde_json::Value;

use super::{translate, written_bytes, ChezCell, ChezSession, Untranslatable};
use crate::kernel::scheme::contracts;
use crate::kernel::scheme::engine::{
    Arguments, Arity, Interrupter, KernelEngine, OutputSink, PrimitiveCall, Reply, Shape, Stream,
};

/// The kernel's own Scheme, evaluated after the prelude.
const KERNEL: &str = include_str!("kernel.ss");

/// The key of the object an argument JSON cannot carry crosses as.
const REFUSED: &str = "\u{0}refused";

/// A session's primitives by name, filled as the kernel is built.
type Primitives = Arc<RwLock<HashMap<String, (Arity, PrimitiveCall)>>>;

/// A session's Chez sandbox with the kernel's plumbing in it.
pub(in crate::kernel::scheme) struct ChezEngine {
    session: ChezSession,
    primitives: Primitives,
    /// The stop request of what the sandbox runs now, or runs next.
    next: Arc<Mutex<CancelToken>>,
    /// Where the cell ports' text goes, once the session bound them.
    sink: Option<OutputSink>,
    /// A definition the sandbox refused, reported by the next load.
    failed: Option<String>,
    /// The names the kernel defined itself: any other the cell protocol
    /// recorded is one the session's cells defined.
    own: HashSet<String>,
}

impl ChezEngine {
    /// A sandbox with the prelude and `kernel.ss` evaluated, no primitive
    /// bound yet.
    ///
    /// # Errors
    ///
    /// Chez could not build it.
    fn new(activation: &Activation) -> anyhow::Result<Self> {
        let primitives: Primitives = Arc::default();
        let table = Arc::clone(&primitives);
        let call = HostFunction::new("%primitive-call", move |request| {
            Ok(dispatch(&table, request))
        });
        let closed = closed_builtins();
        let session = ChezSession::with_hosts(
            activation,
            vec![call],
            &[("kernel.ss", KERNEL), ("the closed builtins", &closed)],
        )?;
        primitives
            .write()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(
                "%translate-source".to_string(),
                (Arity::Exactly(1), Arc::new(translate_source)),
            );
        Ok(Self {
            session,
            primitives,
            next: Arc::default(),
            sink: None,
            failed: None,
            own: HashSet::new(),
        })
    }

    /// Bind `name` in the kernel's own environment to the primitive `call`:
    /// one of the Chez kernel's own (its contract checks, its cell ports),
    /// which no cell reaches.
    fn own_primitive(&mut self, name: &str, arity: Arity, call: PrimitiveCall) {
        self.primitives
            .write()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(name.to_string(), (arity, call));
        let mut program = String::from("(define ");
        translate::write_symbol(name, &mut program);
        program.push_str(" (%primitive ");
        write_string(name, &mut program);
        program.push_str("))");
        self.define(&program);
    }

    /// Copy the kernel's binding of `name` into the cells' environment: the
    /// session's primitives and values are bound for a cell.
    fn publish(&mut self, name: &str) {
        let mut program = String::from("(%publish! '(");
        translate::write_symbol(name, &mut program);
        program.push_str("))");
        self.define(&program);
    }

    /// Evaluate the kernel's own `program`; a failure is reported by the
    /// next load.
    fn define(&mut self, program: &str) {
        let outcome = match Activation::enter() {
            Ok(activation) => self.session.run_raw(&activation, program),
            Err(error) => CellOutcome::Raised(error.to_string()),
        };
        match outcome {
            CellOutcome::Value(_) => {}
            CellOutcome::Raised(text) | CellOutcome::HeapCapExceeded(text) => {
                self.failed
                    .get_or_insert(format!("the kernel's definition failed: {program}: {text}"));
            }
            CellOutcome::Cancelled => {
                self.failed
                    .get_or_insert(format!("the kernel's definition was cancelled: {program}"));
            }
        }
    }

    /// Run `source` under the cell protocol's `runner` with the token in the
    /// slot: what it did, and the names it defines.
    fn run(&mut self, source: &str, runner: &str) -> Result<(ChezCell, Vec<String>), String> {
        let activation = Activation::enter().map_err(|error| error.to_string())?;
        let token = self
            .next
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        self.session
            .run_as(&activation, source, &token, runner)
            .map_err(|reason| match reason {
                Untranslatable::TooDeep => crate::kernel::scheme::limits::source_refusal(source)
                    .unwrap_or_else(|| {
                        "the code is nested too deep for the kernel to compile".to_string()
                    }),
                Untranslatable::Read(error) => format!("Error: Parse: {error}"),
                Untranslatable::Refused(error) => error,
            })
    }

    /// The names the cell protocol recorded as defined at the top level.
    fn defined(&mut self) -> HashSet<String> {
        let written = match Activation::enter() {
            Ok(activation) => self
                .session
                .run_raw(&activation, "(%session-defined-names)"),
            Err(_) => return HashSet::new(),
        };
        match written {
            CellOutcome::Value(written) => written_bytes(&written)
                .map_or_default(|names| names.lines().map(str::to_string).collect()),
            CellOutcome::Raised(_) | CellOutcome::HeapCapExceeded(_) | CellOutcome::Cancelled => {
                HashSet::new()
            }
        }
    }

    /// The names the session's cells defined, sorted.
    fn cell_names(&mut self) -> Vec<String> {
        let mut names: Vec<String> = self
            .defined()
            .into_iter()
            .filter(|name| !self.own.contains(name))
            .collect();
        names.sort();
        names
    }

    /// Run `source` under the cell protocol in `place`, then put each
    /// public function it defines behind its call contract there: each
    /// binding is replaced in place by the function behind its check, so
    /// every caller, the kernel's own included, reaches the check. What the
    /// kernel's own source defines is then copied into the cells'
    /// environment (its `%` helpers included): a cell that rebinds one
    /// rebinds its own copy, and the kernel's functions keep calling the
    /// kernel's.
    fn load_in(&mut self, source: &str, place: Place) -> Result<(), String> {
        if let Some(failed) = self.failed.take() {
            return Err(failed);
        }
        let runner = match place {
            Place::Kernel => "%cell-run",
            Place::Cells => "%cells-run",
        };
        let (ran, defines) = self.run(source, runner)?;
        if let Some(error) = ran.error {
            return Err(error);
        }
        let mut program = String::new();
        for contract in contracts::contracts_of(source)?.iter() {
            let mut name = String::new();
            translate::write_symbol(&contract.function, &mut name);
            match place {
                Place::Kernel => {
                    let _ = write!(program, "(set! {name} (%contract ");
                }
                Place::Cells => {
                    let _ = write!(program, "(%contract-in-cells! '{name} (%contract ");
                }
            }
            write_string(&contract.function, &mut program);
            program.push_str(" '(");
            for keyword in &contract.keywords {
                translate::write_symbol(keyword, &mut program);
                program.push(' ');
            }
            let _ = write!(
                program,
                ") {} {} {} ",
                contract.required,
                contract.optional,
                if contract.variadic { "#t" } else { "#f" }
            );
            write_string(&contract.usage, &mut program);
            match place {
                Place::Kernel => {
                    let _ = writeln!(program, " {name}))");
                }
                Place::Cells => {
                    let _ = writeln!(program, " (top-level-value '{name} %cell-environment)))");
                }
            }
        }
        if place == Place::Kernel {
            program.push_str("(%publish! '(");
            for name in &defines {
                translate::write_symbol(name, &mut program);
                program.push(' ');
            }
            program.push_str("))");
        }
        if !program.is_empty() {
            self.define(&program);
        }
        self.failed.take().map_or(Ok(()), Err)
    }
}

/// Where [`ChezEngine::load_in`] runs a source.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Place {
    /// The kernel's own environment: the kernel's own sources.
    Kernel,
    /// The cells' environment: a skill's source.
    Cells,
}

impl KernelEngine for ChezEngine {
    fn define_primitive(&mut self, name: &str, arity: Arity, call: PrimitiveCall) {
        self.own_primitive(name, arity, call);
        self.publish(name);
    }

    fn define_text(&mut self, name: &str, value: Option<&str>) {
        let mut program = String::from("(define ");
        translate::write_symbol(name, &mut program);
        program.push(' ');
        match value {
            Some(text) => write_string(text, &mut program),
            None => program.push_str("#f"),
        }
        program.push(')');
        self.define(&program);
        self.publish(name);
    }

    fn define_contracts(&mut self, refusals: contracts::Refusals) -> Result<(), String> {
        self.own_primitive(
            "%contract-refusal",
            Arity::Exactly(7),
            Arc::new(move |arguments| {
                let names = |at: usize| -> Result<Vec<Option<String>>, String> {
                    arguments
                        .data(at)?
                        .as_array()
                        .map(|items| {
                            items
                                .iter()
                                .map(|item| item.as_str().map(str::to_string))
                                .collect()
                        })
                        .ok_or_else(|| format!("%contract-refusal: argument {at} is not a list"))
                };
                let count = |at: usize| -> Result<isize, String> {
                    arguments
                        .data(at)?
                        .as_i64()
                        .and_then(|count| isize::try_from(count).ok())
                        .ok_or_else(|| format!("%contract-refusal: argument {at} is not a count"))
                };
                let keywords: Vec<String> = names(1)?.into_iter().flatten().collect();
                let keywords: Vec<&str> = keywords.iter().map(String::as_str).collect();
                let given = names(6)?;
                let given: Vec<contracts::Given<'_>> = given.iter().map(Option::as_deref).collect();
                match contracts::refusal(&contracts::Call {
                    function: arguments.text(0)?,
                    keywords: &keywords,
                    required: count(2)?,
                    optional: count(3)?,
                    variadic: arguments.data(4)?.as_bool() == Some(true),
                    usage: arguments.text(5)?,
                    arguments: &given,
                }) {
                    None => Ok(Reply::Void),
                    Some((class, sentence)) => {
                        refusals.count(class);
                        Err(sentence)
                    }
                }
            }),
        );
        self.failed.take().map_or(Ok(()), Err)
    }

    fn define_output(&mut self, sink: OutputSink) {
        self.sink = Some(Arc::clone(&sink));
        self.own_primitive(
            "%cell-write",
            Arity::Exactly(2),
            Arc::new(move |arguments| {
                let stream = match arguments.text(0)? {
                    "err" => Stream::Errors,
                    _ => Stream::Output,
                };
                sink(stream, arguments.text(1)?.as_bytes());
                Ok(Reply::Void)
            }),
        );
    }

    fn load(&mut self, source: &str) -> Result<(), String> {
        self.load_in(source, Place::Kernel)
    }

    fn load_skill(&mut self, source: &str) -> Result<(), String> {
        self.load_in(source, Place::Cells)
    }

    fn discard_output(&mut self) -> Result<(), String> {
        // Outside a cell the sandbox's ports are the run's own, which
        // nothing reads.
        Ok(())
    }

    fn interrupter(&mut self) -> Interrupter {
        Interrupter(Arc::clone(&self.next))
    }

    fn run_cell(&mut self, code: &str) -> Result<Option<String>, String> {
        let (ran, _) = self.run(code, "%kernel-cell-run")?;
        // What reached the sandbox's own ports instead of the cell's.
        if let Some(sink) = &self.sink {
            for (stream, text) in [
                (Stream::Output, &ran.output),
                (Stream::Errors, &ran.error_output),
            ] {
                if !text.is_empty() {
                    sink(stream, text.as_bytes());
                }
            }
        }
        match ran.error {
            Some(error) => Err(error),
            None => Ok(ran.result),
        }
    }
}

/// `(%translate-source source)` for `eval-string` (`kernel.ss`): the source
/// as the cell protocol takes it (its forms as Chez text, the names it
/// defines, its macros, its references with the heads around each), or the
/// kind and message of the error Steel's reader or compiler refuses it with.
fn translate_source(arguments: &Arguments) -> Result<Reply, String> {
    let source = arguments.text(0)?;
    let refused = |kind: &str, message: String| {
        Ok(Reply::Data(
            serde_json::json!({"kind": kind, "message": message}),
            Shape::Tool,
        ))
    };
    if let Some(refusal) = crate::kernel::scheme::limits::source_refusal(source) {
        return refused("Generic", refusal);
    }
    match super::translate::translate(source) {
        Ok(translated) => Ok(Reply::Data(
            serde_json::json!({
                "forms": translated.forms,
                "defines": translated.names.defines,
                "macros": translated.names.macros,
                "references": translated.names.references.iter().map(|reference| {
                    std::iter::once(&reference.name)
                        .chain(&reference.heads)
                        .collect::<Vec<_>>()
                }).collect::<Vec<_>>(),
            }),
            Shape::Tool,
        )),
        Err(Untranslatable::Read(error)) => refused("Parse", error.to_string()),
        Err(Untranslatable::Refused(error)) => {
            // Rendered as `Error: <Kind>: <message>`.
            let rendered = error.strip_prefix("Error: ").unwrap_or(&error);
            let (kind, message) = rendered.split_once(": ").unwrap_or(("Generic", rendered));
            refused(kind, message.to_string())
        }
        Err(Untranslatable::TooDeep) => refused(
            "Generic",
            "the code is nested too deep for the kernel to compile".to_string(),
        ),
    }
}

/// Every name bound in a fresh engine's cells' environment, as Chez writes
/// it (a gensym as `#{pretty unique}`): what a cell can reach before the
/// session's own primitives and sources are loaded. Those add the kernel's
/// functions, under the names they define, and nothing reserved
/// ([`ChezEngine::load_in`]). (`environment-symbols` lists no uninterned
/// symbol, so the one the ordered code names primitives by,
/// `prelude/core.ss` `%primitive-form`, is not among them.)
///
/// # Errors
///
/// Chez could not build the engine, or the names could not be read.
#[cfg(test)]
pub(super) fn cell_environment_names() -> anyhow::Result<std::collections::BTreeSet<String>> {
    let activation = Activation::enter()?;
    let mut engine = ChezEngine::new(&activation)?;
    let program = "(%chez-string->utf8 (call-with-string-output-port (lambda (port) \
                   (%chez-for-each (lambda (name) (%chez-write name port) (%chez-newline port)) \
                   (environment-symbols %cell-environment)))))";
    match engine.session.run_raw(&activation, program) {
        CellOutcome::Value(written) => Ok(written_bytes(&written)
            .ok_or_else(|| anyhow!("not a bytevector: {written}"))?
            .lines()
            .map(str::to_string)
            .collect()),
        CellOutcome::Raised(text) | CellOutcome::HeapCapExceeded(text) => Err(anyhow!(text)),
        CellOutcome::Cancelled => Err(anyhow!("cancelled")),
    }
}

/// The dialect's builtins a session's kernel closes (files, processes, the
/// loader, the environment, threads, blocking calls and the interpreter's own
/// state), by the names a cell writes: each bound to a procedure raising
/// [`CLOSED_REFUSAL`].
const CLOSED_GLOBALS: &str = include_str!("closed_globals.txt");

/// The Generic error a closed builtin raises.
const CLOSED_REFUSAL: &str =
    "this Steel builtin is closed in a session's kernel: read and write files with \
     fs-read, fs-write and fs-edit, find them with fs-find and fs-grep, and run \
     commands with bash";

/// The program that binds [`CLOSED_GLOBALS`] (`kernel.ss`).
fn closed_builtins() -> String {
    let mut program = String::from("(define (%closed-builtin . arguments) (%steel-raise 'Generic ");
    write_string(CLOSED_REFUSAL, &mut program);
    // The refusal prints as a native function no name was registered for.
    program.push_str("))\n(%procedure-name! %closed-builtin \"#<function>\")\n");
    let mut names = String::new();
    for name in CLOSED_GLOBALS.lines() {
        program.push_str("(define ");
        translate::write_symbol(name, &mut program);
        program.push_str(" %closed-builtin)\n");
        translate::write_symbol(name, &mut names);
        names.push(' ');
    }
    let _ = write!(program, "(%close-builtins! '({names}))");
    program
}

/// Answer one `%primitive-call`: the primitive's name, then each argument's
/// JSON on a line of its own. The reply's first character says what follows
/// (`kernel.ss`).
fn dispatch(primitives: &Primitives, request: &str) -> String {
    let mut lines = request.split('\n');
    let name = lines.next().unwrap_or_default();
    let entry = primitives
        .read()
        .unwrap_or_else(PoisonError::into_inner)
        .get(name)
        .cloned();
    let Some((arity, call)) = entry else {
        return format!("E{name} is not defined in this kernel");
    };
    let arguments = Arguments(
        lines
            .map(|line| match serde_json::from_str::<Value>(line) {
                Ok(Value::Object(fields)) if fields.len() == 1 && fields.contains_key(REFUSED) => {
                    Err(fields[REFUSED].as_str().unwrap_or_default().to_string())
                }
                Ok(value) => Ok(value),
                Err(error) => Err(format!("the argument is not JSON: {error}")),
            })
            .collect(),
    );
    if !arity.admits(arguments.0.len()) {
        return format!("E{name} takes {arity}, got {}", arguments.0.len());
    }
    match call(&arguments) {
        Ok(Reply::Text(text)) => format!("T{text}"),
        Ok(Reply::Void) => "V".to_string(),
        Ok(Reply::Data(value, shape)) => {
            let mut datum = String::from("D");
            write_datum(&value, shape, &mut datum);
            datum
        }
        Err(reason) => format!("E{reason}"),
    }
}

/// `value` as the Chez datum `kernel.ss` reads back as the value `shape`
/// describes ([`Shape`]): an object is a vector of alternating keys and
/// values.
fn write_datum(value: &Value, shape: Shape, out: &mut String) {
    match value {
        Value::Null | Value::Bool(false) => out.push_str("#f"),
        Value::Bool(true) => out.push_str("#t"),
        Value::Number(number) => {
            let whole = match shape {
                Shape::Tool => number.as_i64().map(|whole| whole.to_string()),
                Shape::Rizin => number
                    .as_i64()
                    .map(|whole| whole.to_string())
                    .or_else(|| number.as_u64().map(|whole| whole.to_string())),
            };
            match (whole, number.as_f64()) {
                (Some(whole), _) => out.push_str(&whole),
                (None, Some(float)) => {
                    let _ = write!(out, "{float:?}");
                }
                (None, None) => out.push_str("#f"),
            }
        }
        Value::String(text) => write_string(text, out),
        Value::Array(items) => {
            out.push('(');
            for (at, item) in items.iter().enumerate() {
                if at > 0 {
                    out.push(' ');
                }
                write_datum(item, shape, out);
            }
            out.push(')');
        }
        Value::Object(fields) => {
            out.push_str("#(");
            for (key, item) in fields {
                let name = match shape {
                    Shape::Tool => {
                        let mut name = String::with_capacity(key.len() + 2);
                        for letter in key.chars() {
                            if letter.is_ascii_uppercase() {
                                name.push('-');
                            }
                            name.push(letter.to_ascii_lowercase());
                        }
                        name
                    }
                    Shape::Rizin => key.clone(),
                };
                translate::write_symbol(&name, out);
                out.push(' ');
                write_datum(item, shape, out);
                out.push(' ');
            }
            out.push(')');
        }
    }
}

/// `text` as a Chez string literal.
fn write_string(text: &str, out: &mut String) {
    out.push('"');
    for letter in text.chars() {
        match letter {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\t' => out.push_str("\\t"),
            '\r' => out.push_str("\\r"),
            control if control.is_control() => {
                let _ = write!(out, "\\x{:x};", u32::from(control));
            }
            other => out.push(other),
        }
    }
    out.push('"');
}

/// One piece of work for a session's thread.
type Job = Box<dyn FnOnce(&mut ChezEngine) + Send>;

/// A session's Chez kernel: the thread that holds its engine.
pub(in crate::kernel::scheme) struct ChezKernel {
    /// Taken when the kernel is dropped: the thread ends once it has none.
    jobs: Option<mpsc::Sender<Job>>,
    /// Disconnected when the session's thread has ended, its engine dropped.
    ended: Mutex<mpsc::Receiver<()>>,
    /// The session's thread.
    thread: std::thread::ThreadId,
    /// The names the session's cells defined, as of the last cell's end.
    defined: Arc<Mutex<Vec<String>>>,
    /// Whether a job holds the engine.
    busy: Arc<AtomicBool>,
}

impl ChezKernel {
    /// Run `job` with the engine on the session's thread, and wait for it.
    /// A panic in `job` is raised again here.
    ///
    /// # Errors
    ///
    /// The session's thread has ended.
    pub(in crate::kernel::scheme) fn run<R: Send + 'static>(
        &self,
        job: impl FnOnce(&mut dyn KernelEngine) -> R + Send + 'static,
    ) -> Result<R, String> {
        let (answer, answered) = mpsc::sync_channel(1);
        let (names, busy) = (Arc::clone(&self.defined), Arc::clone(&self.busy));
        self.jobs
            .as_ref()
            .ok_or_else(|| "the Chez kernel's thread has ended".to_string())?
            .send(Box::new(move |engine: &mut ChezEngine| {
                busy.store(true, Ordering::SeqCst);
                let done = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| job(engine)));
                // Before the answer: whoever waits for the cell reads the
                // names it defined.
                *names.lock().unwrap_or_else(PoisonError::into_inner) = engine.cell_names();
                busy.store(false, Ordering::SeqCst);
                let _ = answer.send(done);
            }))
            .map_err(|_| "the Chez kernel's thread has ended".to_string())?;
        match answered.recv() {
            Ok(Ok(done)) => Ok(done),
            Ok(Err(panic)) => std::panic::resume_unwind(panic),
            Err(_) => Err("the Chez kernel's thread ended while it ran the cell".to_string()),
        }
    }

    /// The names the session's cells have defined, sorted; `None` while a
    /// cell holds the engine.
    pub(in crate::kernel::scheme) fn defined_names(&self) -> Option<Vec<String>> {
        if self.busy.load(Ordering::SeqCst) {
            return None;
        }
        Some(
            self.defined
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .clone(),
        )
    }
}

/// Chez's fatal exit (out of memory, an internal error) on a session's
/// thread: the crash log names the session before the process aborts.
fn fatal_exit() {
    crate::session::crash::record_fatal_fault(
        "Chez Scheme hit a fatal fault (out of memory, or an internal error) and ended the process",
    );
}

/// How long a dropped kernel waits for its thread to drop the engine. The
/// engine holds what the session's primitives hold (its rizin sessions,
/// its MCP connections), which are let go with it; a thread still inside a
/// cell nobody waits for any more is not waited for past this.
const ENGINE_DROP_WAIT: std::time::Duration = std::time::Duration::from_secs(2);

impl Drop for ChezKernel {
    fn drop(&mut self) {
        self.jobs.take();
        // Dropped by its own thread's last job, the engine goes when that
        // job returns.
        if std::thread::current().id() != self.thread {
            let _ = self
                .ended
                .get_mut()
                .unwrap_or_else(PoisonError::into_inner)
                .recv_timeout(ENGINE_DROP_WAIT);
        }
    }
}

/// The process's spare engines, taken by the next sessions to start.
static SPARES: Mutex<Vec<ChezEngine>> = Mutex::new(Vec::new());

/// Whether the refill thread is running.
static REFILLING: AtomicBool = AtomicBool::new(false);

/// How many spare engines are built and waiting.
pub(in crate::kernel::scheme) fn spares() -> usize {
    SPARES.lock().unwrap_or_else(PoisonError::into_inner).len()
}

/// Chez's fatal exit goes through [`fatal_exit`] from the first engine the
/// process builds, a spare's included.
fn install_fatal_exit() {
    static FATAL_EXIT: std::sync::Once = std::sync::Once::new();
    FATAL_EXIT.call_once(|| {
        // Another embedder's hook already set stays: it was there first.
        let _ = pa_chez::set_fatal_exit_hook(fatal_exit);
    });
}

/// Build spare engines in the background up to the process's target (one
/// until a session has started, then `keep_spare_scheme_kernels`'), so the
/// next session's kernel does not pay for the sandbox and the prelude (about
/// half a second in a release build, where the session's own part, its
/// primitives and kernel sources, takes about 150 ms). The builds run on a
/// thread of the process's own: no session waits on it.
pub(in crate::kernel::scheme) fn prewarm() {
    if REFILLING.swap(true, Ordering::SeqCst) {
        return;
    }
    install_fatal_exit();
    let spawned = std::thread::Builder::new()
        .name("scheme-chez-spare".to_string())
        .spawn(|| {
            // As many as the process keeps (`keep_spare_scheme_kernels`).
            while spares() < crate::kernel::scheme::spare_goal() {
                match Activation::enter()
                    .map_err(anyhow::Error::from)
                    .and_then(|activation| ChezEngine::new(&activation))
                {
                    Ok(engine) => SPARES
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .push(engine),
                    Err(error) => {
                        // Each session's own start reports the same failure.
                        tracing::error!("a spare Chez engine could not be built: {error:#}");
                        REFILLING.store(false, Ordering::SeqCst);
                        return;
                    }
                }
            }
            REFILLING.store(false, Ordering::SeqCst);
            // A session that took an engine after the last check found this
            // thread still marked as running: its refill is started here.
            if spares() < crate::kernel::scheme::spare_goal() {
                prewarm();
            }
        });
    if spawned.is_err() {
        REFILLING.store(false, Ordering::SeqCst);
    }
}

/// Start a session's Chez kernel: its thread takes the spare engine (or
/// builds one), runs `build` on it, and then serves the session's cells.
/// The thread runs in the calling session's scope and runtime.
///
/// # Errors
///
/// The thread could not start, the engine could not be built, or `build`
/// failed.
pub(in crate::kernel::scheme) async fn start<R: Send + 'static>(
    build: impl FnOnce(&mut dyn KernelEngine) -> anyhow::Result<R> + Send + 'static,
) -> anyhow::Result<(R, ChezKernel)> {
    install_fatal_exit();
    let (jobs, queued) = mpsc::channel::<Job>();
    let (ending, ended) = mpsc::channel::<()>();
    let (ready, readied) = tokio::sync::oneshot::channel();
    let defined = Arc::new(Mutex::new(Vec::new()));
    let busy = Arc::new(AtomicBool::new(false));
    let scope = pa_types::session_scope::current();
    let runtime = tokio::runtime::Handle::current();
    let thread = std::thread::Builder::new()
        .name("scheme-chez".to_string())
        .stack_size(crate::kernel::scheme::limits::cell_stack_bytes())
        .spawn(move || {
            // Dropped last, after the engine: the kernel's drop waits for it.
            let _ending = ending;
            let _scope = pa_types::session_scope::enter(scope);
            let _runtime = runtime.enter();
            let started = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                let activation = Activation::enter()?;
                let spare = SPARES.lock().unwrap_or_else(PoisonError::into_inner).pop();
                crate::kernel::scheme::FIRST_TAKEN.store(true, Ordering::SeqCst);
                let mut engine = spare.map_or_else(|| ChezEngine::new(&activation), Ok)?;
                let done = build(&mut engine)?;
                engine.own = engine.defined();
                anyhow::Ok((engine, done))
            }))
            .unwrap_or_else(|_| Err(anyhow!("the Chez kernel's build panicked")));
            let mut engine = match started {
                Ok((engine, done)) => {
                    if ready.send(Ok(done)).is_err() {
                        return;
                    }
                    engine
                }
                Err(error) => {
                    let _ = ready.send(Err(error));
                    return;
                }
            };
            for job in queued {
                match Activation::enter() {
                    Ok(_activation) => job(&mut engine),
                    // Unreachable once the engine exists: Chez booted.
                    Err(error) => tracing::error!("the Chez kernel's thread: {error}"),
                }
            }
        })
        .map_err(|error| anyhow!("the Chez kernel's thread could not start: {error}"))?;
    let done = readied
        .await
        .map_err(|_| anyhow!("the Chez kernel's thread ended before it was built"))??;
    Ok((
        done,
        ChezKernel {
            jobs: Some(jobs),
            ended: Mutex::new(ended),
            thread: thread.thread().id(),
            defined,
            busy,
        },
    ))
}
