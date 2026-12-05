//! The kernel's Chez Scheme front end: cells run on embedded Chez
//! (`pa-chez`), the kernel's engine, with R6RS and Chez's meaning for the
//! names those define, read by Chez's own reader.
//!
//! A cell's text goes to the sandbox as a string, and the prelude does the
//! rest under the cell protocol (`prelude/core.ss` `%cell-run`): Chez's
//! reader reads it behind the kernel's refusals (`prelude/read.ss`), the
//! front end lowers what it read and finds what it references
//! (`prelude/scope.ss`), the free-identifier check runs, then each
//! top-level form in order; the cell's result is the values of the last
//! form that gave any besides a lone void, and an error ends it, each
//! rendered by the prelude as Chez's REPL shows it. The sandbox's own
//! environment holds the names `whitelist.txt` lists and nothing else; the
//! prelude (and the kernel's plumbing) is evaluated there, and a cell runs
//! in a second environment made from it, the cells' environment: the
//! dialect's builtins, pinned in `open_globals.txt`, and none of the
//! prelude's reserved `%` names (`prelude/core.ss`).
//!
//! [`kernel`] builds a session's kernel on it: the kernel's primitives bound
//! through one host function, its Scheme sources loaded through the cell
//! protocol, and one long-lived thread per session. The compatibility
//! runtime (the dialect's structs, hashes and Steel-only builtins, and the
//! guards on what a call may allocate) is the prelude; the golden corpus
//! (`super::golden`) records what it answers.

#[cfg(test)]
mod confinement_tests;
#[cfg(test)]
mod fuzz_tests;
#[cfg(test)]
mod hash_tests;
pub(super) mod kernel;
mod spares;
#[cfg(test)]
mod tests;

use std::fmt::Write as _;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use pa_chez::{
    Activation, CancelToken, CellOutcome, HostFunction, HostResult, Sandbox, StepBudget,
};

/// The compatibility prelude: Scheme files evaluated in each sandbox before
/// its first cell, in this order. Each file says what it defines and what a
/// later file may extend; `names.ss` reads what the files before it defined,
/// so it stays last.
const PRELUDE: &[(&str, &str)] = &[
    ("core.ss", include_str!("prelude/core.ss")),
    ("print.ss", include_str!("prelude/print.ss")),
    ("errors.ss", include_str!("prelude/errors.ss")),
    ("define.ss", include_str!("prelude/define.ss")),
    ("read.ss", include_str!("prelude/read.ss")),
    ("scope.ss", include_str!("prelude/scope.ss")),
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

/// The builtins a cell can reach (`open_globals.txt`), each of which a
/// kernel definition of the same name would replace for every cell.
#[cfg(test)]
pub(crate) fn open_globals() -> std::collections::BTreeSet<&'static str> {
    include_str!("open_globals.txt").lines().collect()
}

/// One session's Chez sandbox, with the prelude loaded.
pub(crate) struct ChezSession {
    sandbox: Sandbox,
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

/// Who wrote the source the cell protocol reads.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Dialect {
    /// The kernel's own sources and a skill's: `define/kw` defines a
    /// function with keyword and optional parameters, and the call
    /// contracts of what it defines are read.
    Kernel,
    /// A cell: `define/kw` is not one of its names, and a deprecated
    /// spelling is told once per kernel.
    Cell,
}

/// What a source the cell protocol ran defines ([`ChezSession::last_load`]).
#[derive(Debug, Clone, Default, PartialEq, serde::Deserialize)]
pub(crate) struct LastLoad {
    /// The names it defines at the top level.
    pub(crate) defines: Vec<String>,
    /// The call contracts of the public functions a kernel or skill source
    /// defines.
    pub(crate) contracts: Vec<super::contracts::Contract>,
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
            write_symbol(name, &mut declared);
            declared.push(' ');
        }
        declared.push_str("))");
        // Steel's platform builtins answer the constants of the platform the
        // kernel was built for; these are the same constants. Defined before
        // `names.ss`, which names the procedures defined before it.
        let mut platform = String::new();
        for (name, value) in [
            ("current-os!", std::env::consts::OS),
            ("path-separator", std::path::MAIN_SEPARATOR_STR),
            ("target-arch!", std::env::consts::ARCH),
            ("platform-dll-prefix!", std::env::consts::DLL_PREFIX),
            ("platform-dll-extension!", std::env::consts::DLL_EXTENSION),
        ] {
            // A Rust string literal of these ASCII constants reads as the
            // same Scheme string.
            let _ = writeln!(platform, "(define ({name}) {value:?})");
        }
        let (builtins, names_file) = PRELUDE.split_at(PRELUDE.len() - 1);
        let files = builtins
            .iter()
            .copied()
            .chain([("the platform", platform.as_str())])
            .chain(names_file.iter().copied())
            .chain([("the sandbox's names", declared.as_str())])
            .chain(programs.iter().copied())
            .chain([("the cells' environment", "(%open-cells!)")]);
        for (file, source) in files {
            let loaded = sandbox.run_cell(
                activation,
                source,
                &CancelToken::new(),
                &StepBudget::unlimited(),
            );
            match loaded.outcome {
                CellOutcome::Value(_) => {}
                CellOutcome::Raised(text) | CellOutcome::HeapCapExceeded(text) => {
                    return Err(anyhow::anyhow!(
                        "the Chez prelude failed to load {file}: {text}"
                    ));
                }
                CellOutcome::Cancelled | CellOutcome::StepBudgetExhausted(_) => {
                    return Err(anyhow::anyhow!("the Chez prelude was stopped"));
                }
            }
        }
        Ok(Self { sandbox, running })
    }

    /// Runs one cell in the session: its definitions persist for the next.
    #[cfg(test)]
    pub(crate) fn run(
        &mut self,
        activation: &Activation,
        source: &str,
        cancel: &CancelToken,
    ) -> ChezCell {
        self.run_as(
            activation,
            source,
            cancel,
            &StepBudget::unlimited(),
            "%cells-run",
            Dialect::Cell,
        )
    }

    /// [`Self::run`] under the cell protocol's procedure `runner`, called
    /// as `%cells-run` is, within `steps`, read as `dialect` writes it.
    pub(crate) fn run_as(
        &mut self,
        activation: &Activation,
        source: &str,
        cancel: &CancelToken,
        steps: &StepBudget,
        runner: &str,
        dialect: Dialect,
    ) -> ChezCell {
        let mut program = format!("({runner} ");
        write_text(source, &mut program);
        program.push_str(match dialect {
            Dialect::Kernel => " #t)",
            Dialect::Cell => " #f)",
        });
        *self.running.lock().unwrap_or_else(PoisonError::into_inner) = Some(cancel.clone());
        let report = self.sandbox.run_cell(activation, &program, cancel, steps);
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
            // What the cell printed before is kept above this.
            CellOutcome::StepBudgetExhausted(limit) => (
                None,
                Some(format!(
                    "cell stopped: step budget of {limit} steps exhausted (Scheme computation; \
                     waiting in kernel functions takes none). What it printed is kept. Raise the \
                     budget with (session-info \"step-budget\" steps), or make the work smaller."
                )),
            ),
        };
        ChezCell {
            result,
            output: report.output,
            error_output: report.error_output,
            error,
        }
    }

    /// What the last run of the cell protocol read of its source
    /// (`prelude/core.ss` `%last-load`): the names it defines at the top
    /// level and, for a kernel or skill source, the call contracts it
    /// declares. Nothing when it was refused before it ran.
    pub(crate) fn last_load(&mut self, activation: &Activation) -> Result<LastLoad, String> {
        match self.run_raw(activation, "(%last-load)") {
            CellOutcome::Value(written) => {
                let text = written_bytes(&written)
                    .ok_or_else(|| format!("the kernel's load record is not text: {written}"))?;
                serde_json::from_str(&text)
                    .map_err(|error| format!("the kernel's load record does not read: {error}"))
            }
            CellOutcome::Raised(text) | CellOutcome::HeapCapExceeded(text) => Err(text),
            CellOutcome::Cancelled | CellOutcome::StepBudgetExhausted(_) => {
                Err("reading the kernel's load record was stopped".to_string())
            }
        }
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
    /// Evaluate `program`, Chez text, in the sandbox: what the kernel
    /// defines for itself, never a cell. Runs to its end.
    pub(crate) fn run_raw(&mut self, activation: &Activation, program: &str) -> CellOutcome {
        self.sandbox
            .run_cell(
                activation,
                program,
                &CancelToken::new(),
                &StepBudget::unlimited(),
            )
            .outcome
    }
}

/// How often a sleeping cell checks whether it was stopped.
const SLEEP_SLICE: Duration = Duration::from_millis(10);

/// `%host-sleep`: waits the milliseconds `time/sleep-ms` passes (a decimal count), in slices,
/// and answers `stopped` as soon as the running cell is stopped (the cell then ends at its
/// next timer slice), else nothing.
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

/// A symbol: bare when Chez reads the spelling back as this symbol, between
/// bars otherwise (`|#:key|`, `|1+|`, `|#%name|`, `|.|`).
pub(in crate::kernel::scheme) fn write_symbol(name: &str, out: &mut String) {
    if plain_symbol(name) {
        out.push_str(name);
        return;
    }
    out.push('|');
    for character in name.chars() {
        if matches!(character, '|' | '\\') {
            out.push('\\');
        }
        out.push(character);
    }
    out.push('|');
}

/// Whether Chez reads `name`, written bare, as the symbol `name`: ASCII
/// identifier characters only, and nothing that starts like a number or
/// one of Chez's `#` syntaxes.
fn plain_symbol(name: &str) -> bool {
    const SPECIAL: &str = "!$%&*/:<=>?^_~+-.";
    let mut characters = name.chars();
    let Some(first) = characters.next() else {
        return false;
    };
    let ordinary = |c: char| c.is_ascii_alphanumeric() || SPECIAL.contains(c);
    if !name.chars().all(ordinary) {
        return false;
    }
    match first {
        '0'..='9' => false,
        // `+`, `-`, `...`, `->x` are symbols; `+1`, `-.5`, `.5`, `.x` are not.
        '+' | '-' => match characters.next() {
            None => true,
            Some(second) => !second.is_ascii_digit() && second != '.',
        },
        '.' => name == "...",
        _ => true,
    }
}

/// `text` as a Chez string literal that reads back as exactly `text`:
/// every character outside printable ASCII is a `\x<hex>;` escape, so no
/// line ending or separator in it is read as another (Chez reads a line
/// separator in a string as a newline).
pub(in crate::kernel::scheme) fn write_text(text: &str, out: &mut String) {
    out.reserve(text.len() + 2);
    out.push('"');
    for character in text.chars() {
        match character {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            ' '..='~' => out.push(character),
            other => {
                let _ = write!(out, "\\x{:x};", u32::from(other));
            }
        }
    }
    out.push('"');
}
