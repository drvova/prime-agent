//! The engine a session's kernel is built on, as the kernel's build sees it:
//! embedded Chez (`super::chez::kernel`).
//!
//! The kernel's Rust functions are written once, as primitives: their
//! arguments arrive as JSON values ([`Arguments`]) and their reply leaves as
//! a [`Reply`]. An argument a value JSON cannot carry reaches the primitive
//! as the gate's refusal (its text as the dialect shows it), a reply's
//! object becomes a hash, and an `Err` is raised in the cell as a Generic
//! error carrying its text.
//!
//! The kernel's Scheme sources reach the engine through
//! [`KernelEngine::load`], which runs a source and then puts each public
//! function it defines behind its call contract (`super::contracts`).

use std::sync::{Arc, Mutex, PoisonError};

use serde_json::Value;

/// How many arguments a primitive takes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Arity {
    Exactly(usize),
    AtLeast(usize),
}

impl Arity {
    pub(super) fn admits(self, given: usize) -> bool {
        match self {
            Arity::Exactly(count) => given == count,
            Arity::AtLeast(count) => given >= count,
        }
    }
}

impl std::fmt::Display for Arity {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Arity::Exactly(1) => formatter.write_str("one argument"),
            Arity::Exactly(count) => write!(formatter, "{count} arguments"),
            Arity::AtLeast(count) => write!(formatter, "at least {count} arguments"),
        }
    }
}

/// A primitive's arguments: each as the JSON it crosses as, or the text of
/// the refusal of a value JSON cannot carry (too deep, not finite, not
/// data), as the engine shows that error.
pub(super) struct Arguments(pub(super) Vec<Result<Value, String>>);

impl Arguments {
    /// The argument at `at`, or why it is not plain data.
    pub(super) fn data(&self, at: usize) -> Result<&Value, String> {
        match self.0.get(at) {
            Some(Ok(value)) => Ok(value),
            Some(Err(refusal)) => Err(refusal.clone()),
            None => Err(format!("argument {at} is missing")),
        }
    }

    /// The string argument at `at`.
    pub(super) fn text(&self, at: usize) -> Result<&str, String> {
        self.data(at)?
            .as_str()
            .ok_or_else(|| format!("argument {at} is not a string"))
    }

    /// The numeric argument at `at`.
    pub(super) fn number(&self, at: usize) -> Result<f64, String> {
        self.data(at)?
            .as_f64()
            .ok_or_else(|| format!("argument {at} is not a number"))
    }

    /// Every argument, or the first refusal.
    pub(super) fn values(&self) -> Result<Vec<Value>, String> {
        self.0.iter().cloned().collect()
    }
}

/// How a JSON reply becomes a Scheme value: an object an alist of
/// `(key . value)` pairs with symbol keys, in its keys' order, and null the
/// symbol `null`, as the host bridge reads JSON (`chez/prelude/json.ss`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Shape {
    /// The native tools' shape: an object's camelCase keys become kebab-case
    /// symbols, a whole number fitting 64 signed bits is an exact integer,
    /// any other number a float.
    Tool,
    /// rizin's: keys as they are, and a whole number up to 64 unsigned bits
    /// exact.
    Rizin,
}

impl Shape {
    /// The name of the symbol an object's `key` becomes.
    pub(super) fn key(self, key: &str) -> String {
        match self {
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
            Shape::Rizin => key.to_string(),
        }
    }
}

/// What a primitive answers.
#[derive(Debug, Clone, PartialEq)]
pub(super) enum Reply {
    /// A Scheme string.
    Text(String),
    /// A value built from JSON in the given shape.
    Data(Value, Shape),
    /// The dialect's void.
    Void,
}

/// A primitive's body: its reply, or the text raised in the cell.
pub(super) type PrimitiveCall = Arc<dyn Fn(&Arguments) -> Result<Reply, String> + Send + Sync>;

/// Which of a cell's two ports a piece of text was printed to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Stream {
    /// `(current-output-port)`.
    Output,
    /// `(current-error-port)`.
    Errors,
}

/// Where what a cell prints goes: the running cell's output.
pub(super) type OutputSink = Arc<dyn Fn(Stream, &[u8]) + Send + Sync>;

/// What stops the code an engine is running, from another thread: a cell,
/// or a skill's source as it loads. It holds the stop request of what the
/// Chez session runs now, or runs next: a run takes the token in the slot
/// and leaves a fresh one behind.
#[derive(Clone)]
pub(super) struct Interrupter(pub(super) Arc<Mutex<pa_chez::CancelToken>>);

impl Interrupter {
    /// Stop what the engine runs: it stops at its next timer slice.
    pub(super) fn interrupt(&self) {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .cancel();
    }

    /// Let the engine run again once what was interrupted has left it.
    pub(super) fn resume(&self) {
        *self.0.lock().unwrap_or_else(PoisonError::into_inner) = pa_chez::CancelToken::new();
    }
}

/// One step of a session's build that is the same in every session
/// (`super::layout`): what a spare engine does ahead of the session, which
/// the session's build then only binds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Step {
    /// [`KernelEngine::define_primitive`]: the name is bound in a spare,
    /// the primitive's body only by the session that takes it.
    Primitive(&'static str),
    /// A primitive of the engine's own environment, which no cell reaches
    /// ([`KernelEngine::define_contracts`]' `%contract-refusal`,
    /// [`KernelEngine::define_output`]'s `%cell-write`).
    Own(&'static str),
    /// [`KernelEngine::define_text`]: `#f` in a spare, the session's value
    /// once the session binds it.
    Text(&'static str),
    /// [`KernelEngine::load`] of one of the kernel's own sources.
    Source(&'static super::sources::Source),
}

/// The engine a session's kernel is built on, and the cells it runs.
///
/// An implementation binds what the kernel defines in it: a source loaded
/// through [`Self::load`] has each public function behind its call contract,
/// a primitive's arguments and reply cross as [`Arguments`] and [`Reply`]
/// say, and a cell's value and error are rendered as Chez renders them (its
/// `write`, and its REPL's error text). Every method runs on the thread
/// that runs the engine's cells.
pub(super) trait KernelEngine {
    /// Bind `name` to `call`, taking `arity` arguments.
    fn define_primitive(&mut self, name: &str, arity: Arity, call: PrimitiveCall);

    /// Bind `name` to a string, or to `#f` for `None`.
    fn define_text(&mut self, name: &str, value: Option<&str>);

    /// Define `%contract-check`, counting refused calls through `refusals`;
    /// before any source is [`Self::load`]ed.
    ///
    /// # Errors
    ///
    /// Its Scheme definition failed to load.
    fn define_contracts(&mut self, refusals: super::contracts::Refusals) -> Result<(), String>;

    /// Bind the cell ports `%cell-output` and `%cell-errors`, whose text
    /// goes to `sink`.
    fn define_output(&mut self, sink: OutputSink);

    /// Run `source`, then put each public function it defines at the top
    /// level behind its call contract (`super::contracts`).
    ///
    /// # Errors
    ///
    /// The source failed to read or run: the error as the engine shows it.
    fn load(&mut self, source: &str) -> Result<(), String>;

    /// [`Self::load`] a skill's source: code the session's user brought, so
    /// it runs where the session's cells do (the cells' environment), never
    /// with the kernel's own names.
    ///
    /// # Errors
    ///
    /// As [`Self::load`].
    fn load_skill(&mut self, source: &str) -> Result<(), String>;

    /// Send what is printed from now until the next cell to a port nothing
    /// reads.
    ///
    /// # Errors
    ///
    /// The engine refused the port.
    fn discard_output(&mut self) -> Result<(), String>;

    /// What stops the code the engine runs.
    fn interrupter(&mut self) -> Interrupter;

    /// The compute budget every [`Self::run_cell`] runs within: a shared
    /// handle, so a primitive a cell calls reads and changes it, and a
    /// changed limit applies to the running cell from its next timer slice.
    /// A cell that exceeds it ends with an error that says so, keeping what
    /// it printed; the kernel's own sources and a skill's run without it.
    fn step_budget(&mut self) -> pa_chez::StepBudget;

    /// Run `code` as one cell on the cell ports: the rendered value of its
    /// last form that is not void, or the error it ended with.
    ///
    /// # Errors
    ///
    /// The cell raised, or was stopped: the error as the engine shows it.
    fn run_cell(&mut self, code: &str) -> Result<Option<String>, String>;

    /// The next stretch of the cell `cell` that parked in the background
    /// (`super::cell` `parking`): it goes on with `reply`, its wait's reply,
    /// as [`Self::run_cell`] runs a cell, until it ends or parks again; with
    /// no reply its continuation is dropped and nothing runs.
    ///
    /// # Errors
    ///
    /// As [`Self::run_cell`].
    fn resume_cell(&mut self, cell: &str, reply: Option<&str>) -> Result<Option<String>, String>;
}
