//! The differential harness: the same cells on Steel and on Chez, compared.
//!
//! Every phase of the kernel's move to Chez is gated on this instrument. A
//! [`Sequence`] is cells that share one session, so a definition in one is
//! seen by the next. Each sequence runs twice, from a fresh empty working
//! directory each time:
//!
//! - on Steel, in a session kernel built exactly as a session's is
//!   ([`SchemeKernelProvisioner`](super::SchemeKernelProvisioner)), so the kernel's own functions exist;
//! - on Chez, through the front end ([`super::chez`]): Steel's reader, the
//!   translation to Chez text, the compatibility prelude, a sandbox.
//!
//! Neither touches the machine: the Steel kernel's call policy refuses every
//! host request and every side-effecting native (files, commands, the
//! network, subagents), and the Chez sandbox has no such functions bound. A
//! cell that calls one shows the refusal on Steel and an unbound name on
//! Chez, until Phase 3 binds the kernel's functions there too.
//!
//! Each cell is compared as its result shows it: the rendered value of its
//! last non-void form, what it printed to its output and error ports, and
//! the text of the error it ended with ([`Field`]), with every printed
//! hash's entries sorted (Steel's own order changes from engine to engine).
//! Steel's working directory reads as `$CWD`. The [`Report`] gives the
//! match rate, the builtins the differing cells call, and how often each of
//! Steel's builtins (the open globals, `confinement/open_globals.txt`) is
//! called in call position.
//!
//! Some cells are meant to differ: where the kernel on Chez deliberately
//! behaves otherwise than Steel (a redefined function is seen by its earlier
//! callers), an [`Accepted`] divergence names the cell, says why, and pins
//! the result Chez must give instead. Such a cell counts as matched only
//! when Chez gives exactly that.

mod canonical;
mod report;
mod steel;
#[cfg(test)]
mod tests;
mod usage;

use std::path::PathBuf;
use std::time::Duration;

use futures::StreamExt as _;
use serde::{Deserialize, Serialize};

pub use report::Report;

use super::chez::{ChezCell, ChezSession, Untranslatable};

/// How long one cell may run on either engine before it is stopped.
const CELL_LIMIT: Duration = Duration::from_secs(10);

/// How many sequences run at once.
const PARALLEL_SEQUENCES: usize = 4;

/// Cells that share one session, in order.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Sequence {
    /// Where the cells came from (a session file, a corpus entry).
    pub name: String,
    pub cells: Vec<String>,
}

/// One cell's ending on one engine, as its result shows it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct CellRun {
    /// The last non-void value, rendered.
    pub(crate) result: Option<String>,
    pub(crate) output: String,
    pub(crate) error_output: String,
    /// The error the cell ended with.
    pub(crate) error: Option<String>,
}

/// A part of a cell's result that can differ between the engines.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Field {
    Result,
    Output,
    ErrorOutput,
    Error,
}

/// A cell whose Chez result intentionally differs from Steel's, and the
/// result Chez must give instead.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Accepted {
    pub(crate) sequence: String,
    pub(crate) index: usize,
    /// Why the kernel on Chez differs here.
    pub(crate) reason: String,
    pub(crate) chez: CellRun,
}

/// How one cell compared.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case", tag = "kind", content = "detail")]
pub(crate) enum Outcome {
    Match,
    /// An accepted divergence: Chez gave the result pinned for it.
    Accepted,
    /// The fields that differ.
    Differ(Vec<Field>),
    /// The Chez front end cannot run the cell at all, and why.
    ChezUnsupported(String),
}

/// One cell of a sequence, on both engines.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub(crate) struct CellDiff {
    pub(crate) sequence: String,
    pub(crate) index: usize,
    pub(crate) code: String,
    /// Steel's builtins the cell calls (sorted, each once).
    pub(crate) builtins: Vec<String>,
    pub(crate) outcome: Outcome,
    pub(crate) steel: CellRun,
    /// `None` when the front end cannot run the cell.
    pub(crate) chez: Option<CellRun>,
}

/// Runs every sequence on both engines and compares them cell by cell. It
/// builds its own async runtime, so it must not be called from one.
///
/// # Errors
/// An engine could not be started for a sequence, or a temporary working
/// directory could not be made.
pub fn run(sequences: &[Sequence]) -> anyhow::Result<Report> {
    run_accepting(sequences, &[])
}

/// [`run`], with the cells `accepted` names held to their pinned Chez
/// results instead of Steel's.
///
/// # Errors
/// As [`run`].
pub(crate) fn run_accepting(
    sequences: &[Sequence],
    accepted: &[Accepted],
) -> anyhow::Result<Report> {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()?;
    let root =
        std::env::temp_dir().join(format!("pa-kernel-diff-{}", uuid::Uuid::new_v4().simple()));
    let compared = runtime.block_on(async {
        futures::stream::iter(sequences.iter().enumerate())
            .map(|(at, sequence)| compare(sequence, root.join(at.to_string()), accepted))
            .buffered(PARALLEL_SEQUENCES)
            .collect::<Vec<_>>()
            .await
    });
    // Best effort: a failure to remove it leaves an empty directory behind.
    let _ = std::fs::remove_dir_all(&root);
    let mut cells = Vec::new();
    for sequence in compared {
        cells.extend(sequence?);
    }
    Ok(Report::of(cells))
}

/// One sequence on both engines: Steel's session in the fresh working
/// directory `dir`. (Chez needs none: its sandbox reaches no files.)
async fn compare(
    sequence: &Sequence,
    dir: PathBuf,
    accepted: &[Accepted],
) -> anyhow::Result<Vec<CellDiff>> {
    std::fs::create_dir_all(&dir)?;
    let steel = steel::run(&sequence.cells, &dir).await?;
    let cells = sequence.cells.clone();
    let chez = tokio::task::spawn_blocking(move || run_chez(&cells)).await??;
    let mut defined = std::collections::HashSet::new();
    Ok(sequence
        .cells
        .iter()
        .zip(steel)
        .zip(chez)
        .enumerate()
        .map(|(index, ((code, steel), chez))| {
            let builtins = usage::builtins_called(code, &mut defined);
            let (outcome, chez) = match chez {
                Ok(chez) => {
                    let divergence = accepted.iter().find(|divergence| {
                        divergence.sequence == sequence.name && divergence.index == index
                    });
                    let outcome = match divergence {
                        Some(divergence) => match Outcome::from_runs(&divergence.chez, &chez) {
                            Outcome::Match => Outcome::Accepted,
                            differ @ (Outcome::Accepted
                            | Outcome::Differ(_)
                            | Outcome::ChezUnsupported(_)) => differ,
                        },
                        None => Outcome::from_runs(&steel, &chez),
                    };
                    (outcome, Some(chez))
                }
                Err(reason) => (Outcome::ChezUnsupported(reason), None),
            };
            CellDiff {
                sequence: sequence.name.clone(),
                index,
                code: code.clone(),
                builtins,
                outcome,
                steel,
                chez,
            }
        })
        .collect())
}

/// The cells on Chez, in one session, on this (blocking) thread.
fn run_chez(cells: &[String]) -> anyhow::Result<Vec<Result<CellRun, String>>> {
    let activation = pa_chez::Activation::enter()?;
    let mut session = ChezSession::new(&activation)?;
    Ok(cells
        .iter()
        .map(|code| {
            let cancel = pa_chez::CancelToken::new();
            let (finished, done) = std::sync::mpsc::channel::<()>();
            let stopper = cancel.clone();
            // Stops the cell at the limit; ends as soon as the cell does.
            let watchdog = std::thread::spawn(move || {
                if done.recv_timeout(CELL_LIMIT).is_err() {
                    stopper.cancel();
                }
            });
            let ran = session.run(&activation, code, &cancel);
            drop(finished);
            let _ = watchdog.join();
            ran.map(CellRun::from).map_err(|reason| match reason {
                Untranslatable::TooDeep => "the source nests too deep".to_string(),
                Untranslatable::Read(error) => error.to_string(),
                Untranslatable::Refused(error) => error,
            })
        })
        .collect())
}

impl From<ChezCell> for CellRun {
    fn from(cell: ChezCell) -> Self {
        Self {
            result: cell.result,
            output: cell.output,
            error_output: cell.error_output,
            error: cell.error,
        }
        .canonical()
    }
}

impl CellRun {
    /// The run with every printed hash's entries in one order
    /// ([`canonical`]): Steel's order changes from engine to engine.
    fn canonical(self) -> Self {
        Self {
            result: self.result.as_deref().map(canonical::canonical),
            output: canonical::canonical(&self.output),
            error_output: canonical::canonical(&self.error_output),
            error: self.error.as_deref().map(canonical::canonical),
        }
    }
}

impl Outcome {
    fn from_runs(steel: &CellRun, chez: &CellRun) -> Self {
        let fields: Vec<Field> = [
            (Field::Result, steel.result == chez.result),
            (Field::Output, steel.output == chez.output),
            (Field::ErrorOutput, steel.error_output == chez.error_output),
            (Field::Error, steel.error == chez.error),
        ]
        .into_iter()
        .filter_map(|(field, same)| (!same).then_some(field))
        .collect();
        if fields.is_empty() {
            Self::Match
        } else {
            Self::Differ(fields)
        }
    }
}
