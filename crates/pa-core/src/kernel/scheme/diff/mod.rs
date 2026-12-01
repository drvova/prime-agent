//! The differential harness: the same cells on Steel and on Chez, compared.
//!
//! Every phase of the kernel's move to Chez is gated on this instrument. A
//! [`Sequence`] is cells that share one session, so a definition in one is
//! seen by the next. Each sequence runs twice, from a fresh empty working
//! directory each time:
//!
//! - on Steel, in a session kernel built exactly as a session's is
//!   ([`SchemeKernelProvisioner`](super::SchemeKernelProvisioner)), so the kernel's own functions exist;
//! - on Chez, in the same session kernel on the Chez engine
//!   ([`SchemeEngine::Chez`](super::SchemeEngine::Chez)): Steel's reader,
//!   the translation to Chez text, the compatibility prelude, a sandbox, and
//!   the same kernel functions.
//!
//! Neither touches the machine: each kernel's call policy refuses every host
//! request and every side-effecting native (files, commands, the network,
//! subagents), so a cell that calls one shows the same refusal on both.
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
pub(super) mod kernel;
mod report;
#[cfg(test)]
mod tests;
mod usage;

use std::path::PathBuf;
use std::time::Duration;

use futures::StreamExt as _;
use serde::{Deserialize, Serialize};

pub use report::Report;

use super::SchemeEngine;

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
    pub(crate) chez: CellRun,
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

/// One sequence on both engines, each session in a fresh working directory
/// under `dir`.
async fn compare(
    sequence: &Sequence,
    dir: PathBuf,
    accepted: &[Accepted],
) -> anyhow::Result<Vec<CellDiff>> {
    let (steel_dir, chez_dir) = (dir.join("steel"), dir.join("chez"));
    std::fs::create_dir_all(&steel_dir)?;
    std::fs::create_dir_all(&chez_dir)?;
    let (steel, chez) = tokio::join!(
        kernel::run(&sequence.cells, &steel_dir, SchemeEngine::Steel),
        kernel::run(&sequence.cells, &chez_dir, SchemeEngine::Chez),
    );
    let (steel, chez) = (steel?, chez?);
    let mut defined = std::collections::HashSet::new();
    Ok(sequence
        .cells
        .iter()
        .zip(steel)
        .zip(chez)
        .enumerate()
        .map(|(index, ((code, steel), chez))| {
            let builtins = usage::builtins_called(code, &mut defined);
            let divergence = accepted.iter().find(|divergence| {
                divergence.sequence == sequence.name && divergence.index == index
            });
            let outcome = match divergence {
                Some(divergence) => match Outcome::from_runs(&divergence.chez, &chez) {
                    Outcome::Match => Outcome::Accepted,
                    differ @ (Outcome::Accepted | Outcome::Differ(_)) => differ,
                },
                None => Outcome::from_runs(&steel, &chez),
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
