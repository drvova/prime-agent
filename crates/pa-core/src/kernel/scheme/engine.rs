//! The engine a session's kernel is built on, as the kernel's build sees it:
//! Steel's ([`steel`]) or, with the `chez` feature, embedded Chez
//! (`super::chez::kernel`).
//!
//! The kernel's Rust functions are written once, as [`Primitive`]s: their
//! arguments arrive as JSON values ([`Arguments`]) and their reply leaves as
//! a [`Reply`]. Each engine binds them its own way, so a primitive behaves
//! the same on both: an argument a value JSON cannot carry reaches the
//! primitive as the gate's refusal (its text as the engine shows it), a
//! reply's object becomes a hash, and an `Err` is raised in the cell as a
//! Generic error carrying its text.
//!
//! The kernel's Scheme sources reach an engine through [`KernelEngine::load`],
//! which runs a source and then puts each public function it defines behind
//! its call contract (`super::contracts`).

pub(super) mod steel;

/// A test of the kernel's behavior, run on each engine a build has: Steel,
/// and Chez with the `chez` feature. `engine` names the engine the test's
/// kernel is built on (`SchemeKernelOptions::engine`,
/// `SchemeKernelProvisioner::new_on`).
#[cfg(test)]
macro_rules! on_each_engine {
    ($(#[$meta:meta])* async fn $name:ident($engine:ident) $body:block) => {
        mod $name {
            use super::*;

            $(#[$meta])*
            async fn checked($engine: $crate::kernel::scheme::SchemeEngine) $body

            #[tokio::test(flavor = "multi_thread")]
            async fn on_steel() {
                checked($crate::kernel::scheme::SchemeEngine::Steel).await;
            }

            #[cfg(feature = "chez")]
            #[tokio::test(flavor = "multi_thread")]
            async fn on_chez() {
                checked($crate::kernel::scheme::SchemeEngine::Chez).await;
            }
        }
    };
    ($(#[$meta:meta])* fn $name:ident($engine:ident) $body:block) => {
        mod $name {
            use super::*;

            $(#[$meta])*
            fn checked($engine: $crate::kernel::scheme::SchemeEngine) $body

            #[test]
            fn on_steel() {
                checked($crate::kernel::scheme::SchemeEngine::Steel);
            }

            #[cfg(feature = "chez")]
            #[test]
            fn on_chez() {
                checked($crate::kernel::scheme::SchemeEngine::Chez);
            }
        }
    };
}
#[cfg(test)]
pub(crate) use on_each_engine;

use std::sync::Arc;
#[cfg(feature = "chez")]
use std::sync::{Mutex, PoisonError};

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

    /// The list of strings at `at`.
    pub(super) fn texts(&self, at: usize) -> Result<Vec<String>, String> {
        self.data(at)?
            .as_array()
            .and_then(|items| {
                items
                    .iter()
                    .map(|item| item.as_str().map(str::to_string))
                    .collect()
            })
            .ok_or_else(|| format!("argument {at} is not a list of strings"))
    }

    /// Every argument, or the first refusal.
    pub(super) fn values(&self) -> Result<Vec<Value>, String> {
        self.0.iter().cloned().collect()
    }
}

/// How a JSON reply becomes a Scheme value.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Shape {
    /// The native tools' shape (`native::scheme_value`): an object is a hash
    /// whose camelCase keys become kebab-case symbols, null is `#f`, a whole
    /// number fitting 64 signed bits is an exact integer, any other number a
    /// float.
    Tool,
    /// rizin's (`rizin::scheme_value`): keys as they are, null `#f`, and a
    /// whole number up to 64 unsigned bits exact.
    Rizin,
}

/// What a primitive answers.
#[derive(Debug, Clone, PartialEq)]
pub(super) enum Reply {
    /// A Scheme string.
    Text(String),
    /// A value built from JSON in the given shape.
    Data(Value, Shape),
    /// Steel's void.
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
/// or a skill's source as it loads.
#[derive(Clone)]
pub(super) enum Interrupter {
    /// The engine's controller and its macro engine's
    /// (`super::confinement::controllers`).
    Steel(Vec<::steel::steel_vm::ThreadStateController>),
    /// The stop request of what the Chez session runs now, or runs next: a
    /// run takes the token in the slot and leaves a fresh one behind.
    #[cfg(feature = "chez")]
    Chez(Arc<Mutex<pa_chez::CancelToken>>),
}

impl Interrupter {
    /// Stop what the engine runs on `thread`.
    ///
    /// Steel's interrupt is two separate writes (`paused`, then the state),
    /// and its own collections write the same two from the engine's thread.
    /// A thread that returns from a host function between them finds the
    /// engine paused but not interrupted, and parks; Steel never unparks the
    /// thread that runs the engine, so without the unpark here it would stay
    /// parked whatever was raised afterwards. Woken, it reads both again. The
    /// unpark comes after the writes: a thread that parks later finds the
    /// token and does not wait.
    pub(super) fn interrupt(&self, thread: &std::thread::Thread) {
        match self {
            Interrupter::Steel(controllers) => {
                for controller in controllers {
                    controller.interrupt();
                }
                thread.unpark();
            }
            #[cfg(feature = "chez")]
            Interrupter::Chez(next) => next.lock().unwrap_or_else(PoisonError::into_inner).cancel(),
        }
    }

    /// Let the engine run again once what was interrupted has left it.
    pub(super) fn resume(&self) {
        match self {
            Interrupter::Steel(controllers) => {
                for controller in controllers {
                    controller.resume();
                }
            }
            #[cfg(feature = "chez")]
            Interrupter::Chez(next) => {
                *next.lock().unwrap_or_else(PoisonError::into_inner) = pa_chez::CancelToken::new();
            }
        }
    }
}

/// The engine a session's kernel is built on, and the cells it runs.
///
/// An implementation binds what the kernel defines in it so that the same
/// Scheme source and the same primitive behave the same on every engine:
/// a source loaded through [`Self::load`] has each public function behind
/// its call contract, a primitive's arguments and reply cross as
/// [`Arguments`] and [`Reply`] say, and a cell's value and error are
/// rendered as Steel renders them. Every method runs on the thread that
/// runs the engine's cells.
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
    /// it runs where the session's cells do, never with the kernel's own
    /// names (on Chez, the cells' environment; Steel has one environment).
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

    /// Run `code` as one cell on the cell ports: the rendered value of its
    /// last form that is not void, or the error it ended with.
    ///
    /// # Errors
    ///
    /// The cell raised, or was stopped: the error as the engine shows it.
    fn run_cell(&mut self, code: &str) -> Result<Option<String>, String>;
}

/// A session's engine and the thread its cells run on.
pub(super) enum Backend {
    /// A Steel engine. Each cell runs on a thread of its own, whose stack is
    /// known and far larger than a runtime thread's: the depth limits of
    /// [`super::limits`] are what a cell meets first, never the end of the
    /// stack (which would end the process, not the cell). The stack is
    /// address space; only the pages a cell touches are memory, and they go
    /// with the thread.
    Steel {
        /// Boxed: a Steel engine is far larger than a Chez session's handle.
        engine: Box<std::sync::Mutex<steel::SteelKernel>>,
        /// The global names the engine had when the kernel was ready: any
        /// other is one the session's cells defined. (Their position says
        /// nothing: the engine gives a new name the slot of a shadowed one.)
        own_globals: std::collections::HashSet<String>,
    },
    /// A Chez session, whose cells run on its own long-lived thread.
    #[cfg(feature = "chez")]
    Chez(super::chez::kernel::ChezKernel),
}

impl Backend {
    /// Run `job` with the engine on the thread that runs its cells, and wait
    /// for it. A panic in `job` is raised again here: it was recorded where
    /// it was raised, and this thread ends as that one did.
    ///
    /// # Errors
    ///
    /// That thread could not run it: the reason.
    pub(super) fn run_cells<R: Send + 'static>(
        &self,
        job: impl FnOnce(&mut dyn KernelEngine) -> R + Send + 'static,
    ) -> Result<R, String> {
        match self {
            Backend::Steel { engine, .. } => std::thread::scope(|scope| {
                match std::thread::Builder::new()
                    .name("scheme-cell".to_string())
                    .stack_size(super::limits::cell_stack_bytes())
                    .spawn_scoped(scope, || {
                        let mut engine = engine
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner);
                        job(&mut *engine)
                    }) {
                    Ok(cell_thread) => Ok(cell_thread
                        .join()
                        .unwrap_or_else(|panic| std::panic::resume_unwind(panic))),
                    Err(error) => Err(format!("the cell's thread could not start: {error}")),
                }
            }),
            #[cfg(feature = "chez")]
            Backend::Chez(kernel) => kernel.run(job),
        }
    }

    /// The top-level names the session's cells have defined, sorted; `None`
    /// while a cell holds the engine.
    pub(super) fn defined_names(&self) -> Option<Vec<String>> {
        match self {
            Backend::Steel {
                engine,
                own_globals,
            } => {
                let engine = engine.try_lock().ok()?;
                let mut names: Vec<String> = engine
                    .engine
                    .readable_globals(0)
                    .into_iter()
                    .map(|name| name.resolve().to_string())
                    .filter(|name| !own_globals.contains(name))
                    .collect();
                names.sort();
                Some(names)
            }
            #[cfg(feature = "chez")]
            Backend::Chez(kernel) => kernel.defined_names(),
        }
    }
}
