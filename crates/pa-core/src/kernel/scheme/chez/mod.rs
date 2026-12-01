//! The kernel's Chez Scheme front end: Steel cells run on embedded Chez
//! (`pa-chez`).
//!
//! A cell is read with Steel's reader ([`super::reader`]), written back as
//! Chez text ([`translate`]) with what it references ([`scope`]), and run in
//! a session's sandbox under the cell protocol of the compatibility prelude
//! (`prelude/core.ss`): Steel's free-identifier check first, then each
//! top-level form in order; the cell's result is the last value that is not
//! void, and an error ends it, each rendered by the prelude as Steel's cell
//! shows it. The sandbox's own environment holds the names `whitelist.txt`
//! lists and nothing else; the prelude (and the kernel's plumbing) is
//! evaluated there, and a cell runs in a second environment made from it,
//! the cells' environment: the names Steel binds for a cell, pinned in
//! `open_globals.txt`, and none of the prelude's reserved `%` names
//! (`prelude/core.ss`).
//!
//! The differential harness ([`super::diff`]) is the only caller. The
//! compatibility runtime (Steel's printer, errors, definitions and values,
//! then its hashes and builtins) grows in the prelude; the kernel's own
//! functions are not bound yet.

#[cfg(test)]
mod confinement_tests;
#[cfg(test)]
mod hash_tests;
pub(super) mod kernel;
mod scope;
#[cfg(test)]
mod tests;
mod translate;

use std::collections::HashSet;
use std::fmt::Write as _;
use std::sync::{Arc, Mutex, OnceLock, PoisonError};
use std::time::{Duration, Instant};

use pa_chez::{Activation, CancelToken, CellOutcome, HostFunction, HostResult, Sandbox};

#[cfg(test)]
pub(crate) use translate::translate;
pub(crate) use translate::Untranslatable;

/// The compatibility prelude: Scheme files evaluated in each sandbox before
/// its first cell, in this order. Each file says what it defines and what a
/// later file may extend; `names.ss` reads what the files before it defined,
/// so it stays last.
const PRELUDE: &[(&str, &str)] = &[
    ("core.ss", include_str!("prelude/core.ss")),
    ("print.ss", include_str!("prelude/print.ss")),
    ("errors.ss", include_str!("prelude/errors.ss")),
    ("define.ss", include_str!("prelude/define.ss")),
    ("hash.ss", include_str!("prelude/hash.ss")),
    ("json.ss", include_str!("prelude/json.ss")),
    ("checks.ss", include_str!("prelude/checks.ss")),
    ("numbers.ss", include_str!("prelude/numbers.ss")),
    ("lists.ss", include_str!("prelude/lists.ss")),
    ("strings.ss", include_str!("prelude/strings.ss")),
    ("vectors.ss", include_str!("prelude/vectors.ss")),
    ("ports.ss", include_str!("prelude/ports.ss")),
    ("iterators.ss", include_str!("prelude/iterators.ss")),
    ("builtins.ss", include_str!("prelude/builtins.ss")),
    ("names.ss", include_str!("prelude/names.ss")),
];

/// The names of Chez's `scheme-environment` a sandbox exposes; the file says
/// what is left out and why.
const WHITELIST: &str = include_str!("whitelist.txt");

/// The whitelisted names: every line of `whitelist.txt` that is not blank
/// or a `;` comment.
pub(crate) fn whitelist() -> Vec<&'static str> {
    WHITELIST
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty() && !line.starts_with(';'))
        .collect()
}

/// The names that head syntax (a special form or a macro) in a session,
/// which the front end does not write as calls
/// ([`translate::translate_in`]).
#[derive(Default)]
pub(crate) struct Syntax {
    /// The macros the session's cells and the kernel's sources defined.
    defined: Mutex<HashSet<String>>,
}

/// The keywords every sandbox has: the whitelisted ones and the prelude's
/// macros, found by the first sandbox built.
static KEYWORDS: OnceLock<HashSet<String>> = OnceLock::new();

impl Syntax {
    /// Whether `name` heads syntax in the session.
    pub(crate) fn names(&self, name: &str) -> bool {
        KEYWORDS
            .get()
            .is_some_and(|keywords| keywords.contains(name))
            || self
                .defined
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .contains(name)
    }

    /// Note the macros a translated source defines.
    pub(crate) fn define(&self, macros: &[String]) {
        self.defined
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .extend(macros.iter().cloned());
    }
}

/// The names `(define-syntax name ...)` or `(define-syntax (name ...) ...)`
/// define in `source`.
fn defined_macros(source: &str) -> impl Iterator<Item = &str> {
    source.split("(define-syntax ").skip(1).filter_map(|after| {
        let name = after.trim_start_matches('(');
        let end = name.find(|letter: char| letter.is_whitespace() || letter == ')')?;
        Some(&name[..end])
    })
}

/// The keywords of a sandbox whose prelude is loaded: each candidate Chez
/// reads as syntax there.
fn keywords(sandbox: &mut Sandbox, activation: &Activation) -> anyhow::Result<HashSet<String>> {
    let mut program = String::from("(let loop ([names '(");
    for name in whitelist().into_iter().chain(
        PRELUDE
            .iter()
            .flat_map(|(_, source)| defined_macros(source)),
    ) {
        translate::write_symbol(name, &mut program);
        program.push(' ');
    }
    program.push_str(
        ")] [found \"\"]) (if (null? names) (string->utf8 found) (loop (cdr names) \
         (if (eq? (%binding-kind (car names)) 'syntax) \
         (string-append found (symbol->string (car names)) \"\\n\") found))))",
    );
    match sandbox
        .run_cell(activation, &program, &CancelToken::new())
        .outcome
    {
        CellOutcome::Value(written) => Ok(written_bytes(&written)
            .map_or_default(|names| names.lines().map(str::to_string).collect())),
        CellOutcome::Raised(text) | CellOutcome::HeapCapExceeded(text) => {
            Err(anyhow::anyhow!("the sandbox's keywords: {text}"))
        }
        CellOutcome::Cancelled => Err(anyhow::anyhow!("the sandbox's keywords were cancelled")),
    }
}

/// One session's Chez sandbox, with the prelude loaded.
pub(crate) struct ChezSession {
    sandbox: Sandbox,
    syntax: Arc<Syntax>,
    /// The stop request of the cell running now, which `%host-sleep` watches.
    running: Arc<Mutex<Option<CancelToken>>>,
}

/// What one cell did on Chez, as Steel's cell would show it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ChezCell {
    /// The last non-void value, rendered by the prelude.
    pub(crate) result: Option<String>,
    pub(crate) output: String,
    pub(crate) error_output: String,
    /// The error the cell ended with.
    pub(crate) error: Option<String>,
}

impl ChezSession {
    /// A fresh sandbox with the prelude evaluated in it.
    ///
    /// # Errors
    /// Chez could not boot or build the sandbox, or the prelude failed.
    #[cfg(test)]
    pub(crate) fn new(activation: &Activation) -> anyhow::Result<Self> {
        Self::with_hosts(activation, Vec::new(), &[])
    }

    /// A fresh sandbox with `hosts` bound besides the prelude's own, the
    /// prelude evaluated in it and then each of `programs` (the embedder's
    /// own Scheme, by a name for its errors), and the cells' environment
    /// made from what they defined (`prelude/core.ss` `%open-cells!`).
    ///
    /// # Errors
    /// Chez could not boot or build the sandbox, or the prelude or a program
    /// failed.
    pub(crate) fn with_hosts(
        activation: &Activation,
        mut hosts: Vec<HostFunction>,
        programs: &[(&str, &str)],
    ) -> anyhow::Result<Self> {
        let names = whitelist();
        let running = Arc::new(Mutex::new(None));
        let sleep = {
            let running = Arc::clone(&running);
            HostFunction::new("%host-sleep", move |milliseconds| {
                sleep(&running, milliseconds)
            })
        };
        hosts.push(sleep);
        let mut sandbox = Sandbox::new(activation, &names, &hosts)?;
        let mut declared = String::from("(%sandbox-names! '(");
        for name in &names {
            translate::write_symbol(name, &mut declared);
            declared.push(' ');
        }
        declared.push_str("))");
        let files = PRELUDE
            .iter()
            .copied()
            .chain([("the sandbox's names", declared.as_str())])
            .chain(programs.iter().copied())
            .chain([("the cells' environment", "(%open-cells!)")]);
        for (file, source) in files {
            let loaded = sandbox.run_cell(activation, source, &CancelToken::new());
            match loaded.outcome {
                CellOutcome::Value(_) => {}
                CellOutcome::Raised(text) | CellOutcome::HeapCapExceeded(text) => {
                    return Err(anyhow::anyhow!(
                        "the Chez prelude failed to load {file}: {text}"
                    ));
                }
                CellOutcome::Cancelled => {
                    return Err(anyhow::anyhow!("the Chez prelude was cancelled"));
                }
            }
        }
        if KEYWORDS.get().is_none() {
            let found = keywords(&mut sandbox, activation)?;
            // Every sandbox finds the same: a race sets one of them.
            let _ = KEYWORDS.set(found);
        }
        Ok(Self {
            sandbox,
            syntax: Arc::default(),
            running,
        })
    }

    /// Runs one Steel cell in the session: its definitions persist for the
    /// next.
    ///
    /// # Errors
    /// The cell nests too deep to be written as Chez text
    /// ([`Untranslatable::TooDeep`]). A cell Steel's reader or compiler
    /// refuses is not one: it ends with the error Steel raises.
    #[cfg(test)]
    pub(crate) fn run(
        &mut self,
        activation: &Activation,
        source: &str,
        cancel: &CancelToken,
    ) -> Result<ChezCell, Untranslatable> {
        self.run_as(activation, source, cancel, "%cells-run")
            .map(|(cell, _)| cell)
    }

    /// [`Self::run`] under the cell protocol's procedure `runner`, called
    /// as `%cells-run` is: what the cell did, and the names it defines at
    /// the top level (none when it was refused before it ran).
    ///
    /// # Errors
    /// As [`Self::run`].
    pub(crate) fn run_as(
        &mut self,
        activation: &Activation,
        source: &str,
        cancel: &CancelToken,
        runner: &str,
    ) -> Result<(ChezCell, Vec<String>), Untranslatable> {
        let refused = |error: String| {
            (
                ChezCell {
                    result: None,
                    output: String::new(),
                    error_output: String::new(),
                    error: Some(error),
                },
                Vec::new(),
            )
        };
        let syntax = Arc::clone(&self.syntax);
        let translated = match translate::translate_in(source, Some(&|name| syntax.names(name))) {
            Ok(translated) => {
                self.syntax.define(&translated.names.macros);
                translated
            }
            Err(Untranslatable::Read(error)) => {
                return Ok(refused(format!("Error: Parse: {error}")))
            }
            Err(Untranslatable::Refused(error)) => return Ok(refused(error)),
            Err(Untranslatable::TooDeep) => return Err(Untranslatable::TooDeep),
        };
        let symbols = |names: &mut dyn Iterator<Item = &str>, program: &mut String| {
            program.push_str(" '(");
            for name in names {
                translate::write_symbol(name, program);
                program.push(' ');
            }
            program.push(')');
        };
        let names = &translated.names;
        let mut program = format!("({runner} '(");
        for reference in &names.references {
            program.push('(');
            translate::write_symbol(&reference.name, &mut program);
            for head in &reference.heads {
                program.push(' ');
                translate::write_symbol(head, &mut program);
            }
            program.push(')');
        }
        program.push(')');
        symbols(&mut names.defines.iter().map(String::as_str), &mut program);
        symbols(&mut names.macros.iter().map(String::as_str), &mut program);
        program.push_str(" '(");
        for form in &translated.forms {
            let _ = writeln!(program, "{form}");
        }
        program.push_str("))");
        *self.running.lock().unwrap_or_else(PoisonError::into_inner) = Some(cancel.clone());
        let report = self.sandbox.run_cell(activation, &program, cancel);
        *self.running.lock().unwrap_or_else(PoisonError::into_inner) = None;
        let (result, error) = match report.outcome {
            CellOutcome::Value(written) => match written_bytes(&written) {
                Some(reply) => match reply.split_at_checked(1) {
                    Some(("V", text)) => (Some(text.to_string()), None),
                    Some(("E", text)) => (None, Some(text.to_string())),
                    _ => (None, None),
                },
                None => (None, None),
            },
            CellOutcome::Raised(text) | CellOutcome::HeapCapExceeded(text) => (None, Some(text)),
            CellOutcome::Cancelled => (None, Some("the cell was stopped".to_string())),
        };
        Ok((
            ChezCell {
                result,
                output: report.output,
                error_output: report.error_output,
                error,
            },
            translated.names.defines,
        ))
    }
}

impl Drop for ChezSession {
    fn drop(&mut self) {
        // What the session's cells defined is held by the cells'
        // environment, which the sandbox's own clearing does not reach.
        if let Ok(activation) = Activation::enter() {
            self.run_raw(&activation, "(%close-cells!)");
        }
    }
}

impl ChezSession {
    /// The names that head syntax in this session.
    pub(crate) fn syntax(&self) -> Arc<Syntax> {
        Arc::clone(&self.syntax)
    }

    /// Evaluate `program`, Chez text, in the sandbox: what the kernel
    /// defines for itself, never a cell. Runs to its end.
    pub(crate) fn run_raw(&mut self, activation: &Activation, program: &str) -> CellOutcome {
        self.sandbox
            .run_cell(activation, program, &CancelToken::new())
            .outcome
    }
}

/// How often a sleeping cell checks whether it was stopped.
const SLEEP_SLICE: Duration = Duration::from_millis(10);

/// `%host-sleep`: waits the milliseconds `time/sleep-ms` passes (a decimal count), in slices,
/// and answers `stopped` as soon as the running cell is stopped (the cell then ends at its
/// next engine slice), else nothing.
fn sleep(running: &Mutex<Option<CancelToken>>, milliseconds: &str) -> HostResult {
    let milliseconds: u64 = milliseconds
        .parse()
        .map_err(|_| format!("not a count of milliseconds: {milliseconds}"))?;
    let token = running
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .clone();
    // A wait past what an `Instant` holds lasts until the cell is stopped.
    let until = Instant::now().checked_add(Duration::from_millis(milliseconds));
    loop {
        if token.as_ref().is_some_and(CancelToken::is_cancelled) {
            return Ok("stopped".to_string());
        }
        let left = until.map_or(SLEEP_SLICE, |until| {
            until.saturating_duration_since(Instant::now())
        });
        if left.is_zero() {
            return Ok(String::new());
        }
        std::thread::sleep(left.min(SLEEP_SLICE));
    }
}

/// The text of the bytevector `%cell-run` returns, from Chez's written form
/// of it (`#vu8(86 104 105)`); anything else is no text.
pub(crate) fn written_bytes(written: &str) -> Option<String> {
    let inner = written.strip_prefix("#vu8(")?.strip_suffix(')')?;
    let bytes: Option<Vec<u8>> = inner
        .split_whitespace()
        .map(|byte| byte.parse().ok())
        .collect();
    Some(String::from_utf8_lossy(&bytes?).into_owned())
}
