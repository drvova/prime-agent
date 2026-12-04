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
//! Building a sandbox with the prelude and `kernel.ss` takes about a third
//! of a second, and compiling the kernel's own sources about a tenth more,
//! so the process keeps spares built ahead ([`prewarm`], `spares.rs`) with
//! both done: a spare holds the kernel's layout (`super::super::layout`),
//! whose primitives are names the session that takes it binds. That
//! session's build, on its own thread, binds what is its own (each
//! primitive's body, its values, its MCP servers' and skills' sources) and
//! takes no listed step again ([`build_spare`]).

use std::collections::{HashMap, HashSet};
use std::fmt::Write as _;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex, PoisonError, RwLock};

use anyhow::anyhow;
use pa_chez::{Activation, CancelToken, CellOutcome, HostFunction, StepBudget};
use serde_json::Value;

use super::spares::Spares;
use super::{translate, written_bytes, ChezCell, ChezSession, Dialect, Untranslatable};
use crate::kernel::scheme::contracts;
use crate::kernel::scheme::engine::{
    Arguments, Arity, Interrupter, KernelEngine, OutputSink, PrimitiveCall, Reply, Shape, Step,
    Stream,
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
    /// The compute budget of each cell ([`KernelEngine::run_cell`]); the
    /// kernel's own sources and a skill's run without one.
    steps: StepBudget,
    /// Where the cell ports' text goes, once the session bound them.
    sink: Option<OutputSink>,
    /// A definition the sandbox refused, reported by the next load.
    failed: Option<String>,
    /// The names the kernel defined itself: any other the cell protocol
    /// recorded is one the session's cells defined.
    own: HashSet<String>,
    /// What of the kernel's layout a spare holds, until the build of the
    /// session that took it ends.
    prebuilt: Option<Prebuilt>,
    /// What the session's build did here.
    #[cfg(test)]
    record: BuildRecord,
}

/// The layout's steps a spare took ([`build_spare`]) that the
/// build of the session taking it has not reached yet, and what that build
/// bound meanwhile.
#[derive(Default)]
struct Prebuilt {
    /// The primitives bound for the cells too, by name.
    primitives: HashSet<&'static str>,
    /// The kernel's own primitives, by name.
    own: HashSet<&'static str>,
    /// The sources run, each with the names it defines.
    sources: HashMap<&'static str, Vec<String>>,
    /// The names the session's build bound in the kernel's environment.
    kernel_bound: HashSet<String>,
    /// The names the session's build bound in the cells' environment.
    cells_bound: HashSet<String>,
    /// Whether a source of the session's build failed part way, binding
    /// names no one knows.
    unknown: bool,
}

impl Prebuilt {
    /// Mark `names` bound by the session's build in `place`; one bound in
    /// the kernel's environment is published to the cells' too.
    fn bound<'a>(&mut self, names: impl IntoIterator<Item = &'a str>, place: Place) {
        for name in names {
            if place == Place::Kernel {
                self.kernel_bound.insert(name.to_string());
            }
            self.cells_bound.insert(name.to_string());
        }
    }
}

/// What a session's build did in its engine, as a test reads it.
#[cfg(test)]
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(super) struct BuildRecord {
    /// How many of the kernel's own sources it compiled and ran.
    pub(super) compiled: usize,
    /// Each step it took itself, by kind and name (a source by its text).
    pub(super) steps: Vec<(&'static str, String)>,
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
            steps: StepBudget::unlimited(),
            sink: None,
            failed: None,
            own: HashSet::new(),
            prebuilt: None,
            #[cfg(test)]
            record: BuildRecord::default(),
        })
    }

    /// Put `call` in the engine's table under `name`: what the procedure
    /// bound to `name` calls.
    fn bind_call(&self, name: &str, arity: Arity, call: PrimitiveCall) {
        self.primitives
            .write()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(name.to_string(), (arity, call));
    }

    /// Bind `name` in the kernel's own environment to the procedure that
    /// calls whatever the table holds under `name` when it is called.
    fn bind_name(&mut self, name: &str) {
        let mut program = String::from("(define ");
        translate::write_symbol(name, &mut program);
        program.push_str(" (%primitive ");
        write_string(name, &mut program);
        program.push_str("))");
        self.define(&program);
    }

    /// Bind `name` in the kernel's own environment to the primitive `call`:
    /// one of the Chez kernel's own (its contract checks, its cell ports),
    /// which no cell reaches.
    fn own_primitive(&mut self, name: &str, arity: Arity, call: PrimitiveCall) {
        self.bind_call(name, arity, call);
        if let Some(prebuilt) = &mut self.prebuilt {
            if prebuilt.own.remove(name) {
                return;
            }
            prebuilt.bound([name], Place::Kernel);
        }
        #[cfg(test)]
        self.record.steps.push(("own", name.to_string()));
        self.bind_name(name);
    }

    /// Bind `name` to `value`, or to `#f`, in the kernel's environment and
    /// the cells'.
    fn text(&mut self, name: &str, value: Option<&str>) {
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

    /// Copy the kernel's binding of `name` into the cells' environment: the
    /// session's primitives and values are bound for a cell.
    fn publish(&mut self, name: &str) {
        self.publish_all([name]);
    }

    /// [`Self::publish`] each of `names`.
    fn publish_all<'a>(&mut self, names: impl IntoIterator<Item = &'a str>) {
        let mut program = String::from("(%publish! '(");
        for name in names {
            translate::write_symbol(name, &mut program);
            program.push(' ');
        }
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
            CellOutcome::Cancelled | CellOutcome::StepBudgetExhausted(_) => {
                self.failed
                    .get_or_insert(format!("the kernel's definition was stopped: {program}"));
            }
        }
    }

    /// Run `source` under the cell protocol's `runner` with the token in the
    /// slot, within `steps`: what it did, and the names it defines.
    fn run(
        &mut self,
        source: &str,
        runner: &str,
        dialect: Dialect,
        steps: &StepBudget,
    ) -> Result<(ChezCell, Vec<String>), String> {
        let activation = Activation::enter().map_err(|error| error.to_string())?;
        let token = self
            .next
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        self.session
            .run_as(&activation, source, &token, steps, runner, dialect)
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
            CellOutcome::Raised(_)
            | CellOutcome::HeapCapExceeded(_)
            | CellOutcome::Cancelled
            | CellOutcome::StepBudgetExhausted(_) => HashSet::new(),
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
    /// kernel's. The names the source defines.
    fn load_in(&mut self, source: &str, place: Place) -> Result<Vec<String>, String> {
        if let Some(failed) = self.failed.take() {
            return Err(failed);
        }
        #[cfg(test)]
        if place == Place::Kernel {
            self.record.compiled += 1;
        }
        let runner = match place {
            Place::Kernel => "%cell-run",
            Place::Cells => "%cells-run",
        };
        let (ran, defines) = self.run(source, runner, Dialect::Kernel, &StepBudget::unlimited())?;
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
        self.failed.take().map_or(Ok(defines), Err)
    }

    /// [`Self::load_in`] a source of the session's build. A source the
    /// spare ran (the layout's) is not run again, unless a step of the
    /// session's build has since bound a name it defines in the kernel's
    /// environment, or failed part way: then it runs, so its definitions
    /// win as the build's order has them. A name the build bound only in
    /// the cells' environment (a skill's) is copied there from the
    /// kernel's again.
    fn load_session(&mut self, source: &str, place: Place) -> Result<(), String> {
        if let (Some(prebuilt), Place::Kernel) = (&mut self.prebuilt, place) {
            if let Some(defines) = prebuilt.sources.remove(source) {
                if !prebuilt.unknown
                    && !defines
                        .iter()
                        .any(|name| prebuilt.kernel_bound.contains(name))
                {
                    let shadowed: Vec<String> = defines
                        .into_iter()
                        .filter(|name| prebuilt.cells_bound.contains(name))
                        .collect();
                    if !shadowed.is_empty() {
                        self.publish_all(shadowed.iter().map(String::as_str));
                    }
                    return self.failed.take().map_or(Ok(()), Err);
                }
            }
        }
        #[cfg(test)]
        self.record.steps.push(("source", source.to_string()));
        let loaded = self.load_in(source, place);
        if let Some(prebuilt) = &mut self.prebuilt {
            match &loaded {
                Ok(defines) => prebuilt.bound(defines.iter().map(String::as_str), place),
                // What it bound before it failed is not known.
                Err(_) => prebuilt.unknown = true,
            }
        }
        loaded.map(drop)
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
        self.bind_call(name, arity, call);
        if let Some(prebuilt) = &mut self.prebuilt {
            if prebuilt.primitives.remove(name) {
                return;
            }
            prebuilt.bound([name], Place::Kernel);
        }
        #[cfg(test)]
        self.record.steps.push(("primitive", name.to_string()));
        self.bind_name(name);
        self.publish(name);
    }

    fn define_text(&mut self, name: &str, value: Option<&str>) {
        // A spare bound it to `#f`: the session's value is bound either way.
        if let Some(prebuilt) = &mut self.prebuilt {
            prebuilt.bound([name], Place::Kernel);
        }
        #[cfg(test)]
        self.record.steps.push(("text", name.to_string()));
        self.text(name, value);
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
        self.load_session(source, Place::Kernel)
    }

    fn load_skill(&mut self, source: &str) -> Result<(), String> {
        self.load_session(source, Place::Cells)
    }

    fn discard_output(&mut self) -> Result<(), String> {
        // Outside a cell the sandbox's ports are the run's own, which
        // nothing reads.
        Ok(())
    }

    fn interrupter(&mut self) -> Interrupter {
        Interrupter(Arc::clone(&self.next))
    }

    fn step_budget(&mut self) -> StepBudget {
        self.steps.clone()
    }

    fn run_cell(&mut self, code: &str) -> Result<Option<String>, String> {
        let steps = self.steps.clone();
        let (ran, _) = self.run(code, "%kernel-cell-run", Dialect::Cell, &steps)?;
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
    match super::translate::translate(source, Dialect::Cell) {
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
        CellOutcome::Cancelled | CellOutcome::StepBudgetExhausted(_) => Err(anyhow!("stopped")),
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

/// Set and signalled when a kernel's start is dropped (its session stopped),
/// so its thread stops waiting for a spare of `pool`.
struct Abandoned {
    stopped: Arc<AtomicBool>,
    pool: &'static Spares<ChezEngine>,
}

impl Drop for Abandoned {
    fn drop(&mut self) {
        self.stopped.store(true, Ordering::SeqCst);
        self.pool.wake();
    }
}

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
    /// What the session's build did in the engine.
    #[cfg(test)]
    pub(super) record: BuildRecord,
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
pub(in crate::kernel::scheme) static SPARES: Spares<ChezEngine> = Spares::new();

/// How many spare engines are built and waiting.
pub(in crate::kernel::scheme) fn spares() -> usize {
    SPARES.len()
}

/// A spare engine's build, on the refill thread: the sandbox, then the
/// kernel's layout (`super::super::layout`) taken ahead of any session.
/// Every primitive is bound by name with no body (a call before a session
/// binds one is refused), every session value is `#f`, and every source is
/// run behind its contracts. The build of the session that takes the
/// engine binds the bodies and values and runs no listed source again.
///
/// # Errors
///
/// Chez could not build the sandbox, a step failed, or the build panicked:
/// the session that would have taken the engine builds its own.
fn build_spare() -> anyhow::Result<ChezEngine> {
    std::panic::catch_unwind(|| {
        let activation = Activation::enter()?;
        let mut engine = ChezEngine::new(&activation)?;
        let mut prebuilt = Prebuilt::default();
        for step in crate::kernel::scheme::layout::steps() {
            match step {
                Step::Primitive(name) => {
                    engine.bind_name(name);
                    engine.publish(name);
                    prebuilt.primitives.insert(name);
                }
                Step::Own(name) => {
                    engine.bind_name(name);
                    prebuilt.own.insert(name);
                }
                Step::Text(name) => engine.text(name, None),
                Step::Source(source) => {
                    let defines = engine
                        .load_in(source, Place::Kernel)
                        .map_err(|error| anyhow!("a kernel source failed to load: {error}"))?;
                    prebuilt.sources.insert(source, defines);
                }
            }
        }
        if let Some(failed) = engine.failed.take() {
            return Err(anyhow!(failed));
        }
        #[cfg(test)]
        {
            engine.record = BuildRecord::default();
        }
        engine.prebuilt = Some(prebuilt);
        Ok(engine)
    })
    .unwrap_or_else(|_| Err(anyhow!("the spare Chez engine's build panicked")))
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
/// next session's kernel does not pay for the sandbox, the prelude and the
/// kernel's sources (about 0.3 s in a release build, after Chez's one-time
/// boot of about 60 ms, and about 0.1 s more for the sources). The builds
/// run on a thread of the process's own: no daemon boot or accept waits on it, and a
/// session that starts meanwhile waits only for the build it would take
/// ([`Spares::take`]).
pub(in crate::kernel::scheme) fn prewarm() {
    install_fatal_exit();
    SPARES.refill(crate::kernel::scheme::spare_goal, build_spare);
}

/// Start a session's Chez kernel: its thread takes a spare engine of `pool`
/// (the process's is [`SPARES`]; the one being built when no other session
/// waits for it, or else builds its own), runs `build` on it, and then
/// serves the session's cells. The thread runs in the calling session's
/// scope and runtime. A start that is dropped stops the thread's wait for a
/// spare, and a spare it took unused goes back to the pool.
///
/// # Errors
///
/// The thread could not start, the engine could not be built, or `build`
/// failed.
pub(in crate::kernel::scheme) async fn start<R: Send + 'static>(
    pool: &'static Spares<ChezEngine>,
    build: impl FnOnce(&mut dyn KernelEngine) -> anyhow::Result<R> + Send + 'static,
) -> anyhow::Result<(R, ChezKernel)> {
    install_fatal_exit();
    let (jobs, queued) = mpsc::channel::<Job>();
    let (ending, ended) = mpsc::channel::<()>();
    let (ready, readied) = tokio::sync::oneshot::channel();
    let defined = Arc::new(Mutex::new(Vec::new()));
    let busy = Arc::new(AtomicBool::new(false));
    #[cfg(test)]
    let recorded = Arc::new(Mutex::new(BuildRecord::default()));
    #[cfg(test)]
    let recording = Arc::clone(&recorded);
    let abandoned = Abandoned {
        stopped: Arc::default(),
        pool,
    };
    let stopped = Arc::clone(&abandoned.stopped);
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
                let spare = pool.take(&stopped);
                if ready.is_closed() {
                    if let Some(spare) = spare {
                        pool.give_back(spare);
                    }
                    return Err(anyhow!("the Chez kernel's start was dropped"));
                }
                crate::kernel::scheme::FIRST_TAKEN.store(true, Ordering::SeqCst);
                let activation = Activation::enter()?;
                let mut engine = spare.map_or_else(|| ChezEngine::new(&activation), Ok)?;
                let done = build(&mut engine)?;
                // The build is over: every later step is taken in full.
                if let Some(left) = engine.prebuilt.take() {
                    if !(left.primitives.is_empty()
                        && left.own.is_empty()
                        && left.sources.is_empty())
                    {
                        // A listed step the build no longer takes stays in
                        // every spare (`a_session_on_a_spare_compiles_no_kernel_source` fails for it).
                        tracing::warn!(
                            "the kernel's layout lists steps the session's build did not take: \
                             primitives {:?}, own primitives {:?}, {} sources",
                            left.primitives,
                            left.own,
                            left.sources.len()
                        );
                    }
                }
                engine.own = engine.defined();
                #[cfg(test)]
                {
                    *recording.lock().unwrap_or_else(PoisonError::into_inner) =
                        std::mem::take(&mut engine.record);
                }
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
    #[cfg(test)]
    let record = std::mem::take(&mut *recorded.lock().unwrap_or_else(PoisonError::into_inner));
    Ok((
        done,
        ChezKernel {
            jobs: Some(jobs),
            ended: Mutex::new(ended),
            thread: thread.thread().id(),
            defined,
            busy,
            #[cfg(test)]
            record,
        },
    ))
}

#[cfg(test)]
mod tests {
    use std::hash::{Hash as _, Hasher as _};

    use super::*;
    use crate::kernel::scheme::{build, layout, SchemeKernelOptions, SchemeKernelProvisioner};

    /// A record's steps as one line each, a source by a hash of its text and
    /// its first line.
    fn shown(steps: impl IntoIterator<Item = (&'static str, String)>) -> Vec<String> {
        steps
            .into_iter()
            .map(|(kind, name)| {
                if kind != "source" {
                    return format!("{kind} {name}");
                }
                let mut hasher = std::collections::hash_map::DefaultHasher::new();
                name.hash(&mut hasher);
                let first = name.trim().lines().next().unwrap_or_default();
                format!("source {:016x} {first}", hasher.finish())
            })
            .collect()
    }

    /// A kernel for `provisioner`'s session on an engine of `pool`: what its
    /// build compiled, its steps, and what its first cells answer.
    async fn session_on(
        pool: &'static Spares<ChezEngine>,
        provisioner: &SchemeKernelProvisioner,
    ) -> (usize, Vec<String>, Vec<Result<Option<String>, String>>) {
        let inputs = provisioner.state.build_inputs();
        let (_built, kernel) = start(pool, move |engine| build(engine, inputs))
            .await
            .unwrap();
        let answers = kernel
            .run(|engine| {
                [
                    // A session value, behind its contract.
                    "(session-info \"cwd\")",
                    // A contract's refusal: the kernel's own primitive.
                    "(fs-read \"a.txt\" #:nope 1)",
                    // A primitive's body, behind the call policy.
                    "(fs-read \"a.txt\")",
                    // A kernel source of pure Scheme (miniKanren).
                    "(mk-run* (lambda (q) (mk-membero q '(1 2))))",
                ]
                .map(|cell| engine.run_cell(cell))
                .to_vec()
            })
            .unwrap();
        (
            kernel.record.compiled,
            shown(kernel.record.steps.clone()),
            answers,
        )
    }

    /// A session that takes a spare compiles none of the kernel's sources
    /// and binds only its own values, and its kernel answers as one built
    /// on its own engine; that one takes exactly the layout's steps, so the
    /// layout lists the build as it is.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_session_on_a_spare_compiles_no_kernel_source() {
        /// Never filled: the session builds its own engine.
        static EMPTY: Spares<ChezEngine> = Spares::new();
        /// Holds one spare.
        static BUILT: Spares<ChezEngine> = Spares::new();
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("a.txt"), "read\n").unwrap();
        let provisioner = SchemeKernelProvisioner::with_options(SchemeKernelOptions {
            cwd: dir.path().to_path_buf(),
            ..SchemeKernelOptions::default()
        });
        let layout = layout::steps();
        let sources = layout
            .iter()
            .filter(|step| matches!(step, Step::Source(_)))
            .count();
        let (compiled, steps, answers) = session_on(&EMPTY, &provisioner).await;
        let listed = shown(layout.into_iter().map(|step| match step {
            Step::Primitive(name) => ("primitive", name.to_string()),
            Step::Own(name) => ("own", name.to_string()),
            Step::Text(name) => ("text", name.to_string()),
            Step::Source(source) => ("source", source.to_string()),
        }));
        assert_eq!((compiled, steps), (sources, listed));
        BUILT.give_back(build_spare().unwrap());
        assert_eq!(
            session_on(&BUILT, &provisioner).await,
            (
                0,
                vec![
                    "text %session-cwd".to_string(),
                    "text %session-id".to_string(),
                    "text %session-artifact-dir".to_string(),
                ],
                answers
            )
        );
    }
}
