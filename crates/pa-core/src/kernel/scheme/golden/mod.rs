//! The golden corpus: the kernel's own results, recorded and replayed.
//!
//! The corpus pins the language cells speak. Its cells' results on the
//! kernel are recorded (`corpus/expected.jsonl`), and the kernel must give
//! exactly those, every cell. A change to what a cell answers re-records
//! the corpus (a bless), so the record's diff is the change's list of
//! user-visible differences, which review reads. A [`Sequence`] is cells
//! that share one session, so a definition in one is seen by the next. Each
//! sequence runs in a fresh empty working directory, in a session kernel
//! built exactly as a session's is
//! ([`SchemeKernelProvisioner`](super::SchemeKernelProvisioner)), so the
//! kernel's own functions exist. It touches nothing: its call policy
//! refuses every host request and every side-effecting native (files,
//! commands, the network, subagents), so a cell that calls one shows the
//! refusal.
//!
//! Each cell is compared as its result shows it: the rendered value of its
//! last non-void form, what it printed to its output and error ports, and
//! the text of the error it ended with ([`Field`]), with every printed
//! hash's entries sorted ([`canonical`]). The working directory reads as
//! `$CWD`. The [`Report`] gives the counts, the builtins the differing
//! cells call, and how often each builtin (the names a cell can reach,
//! `chez/open_globals.txt`) is called in call position.

mod canonical;
pub(super) mod kernel;
mod report;
#[cfg(test)]
mod tests;
mod usage;

use std::collections::HashMap;
use std::path::PathBuf;
use std::time::Duration;

use futures::StreamExt as _;
use pa_chez::Activation;
use serde::{Deserialize, Serialize};

pub(crate) use report::Report;

/// How long one cell may run before it is stopped.
const CELL_LIMIT: Duration = Duration::from_secs(10);

/// How many sequences run at once.
const PARALLEL_SEQUENCES: usize = 4;

/// Held while the corpus replays ([`PARALLEL_SEQUENCES`] kernels at once,
/// every core of a 4-vCPU CI runner for about a minute) and by each test
/// that bounds a computation's wall-clock time, so such a bound is never
/// measured on cores the replay saturates. Which tests overlap otherwise
/// depends on how many others libtest schedules between them.
pub(crate) static CPU_SATURATION_LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

/// Cells that share one session, in order.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Sequence {
    /// Where the cells came from (a test, a reference example, a builtin).
    pub(crate) name: String,
    pub(crate) cells: Vec<String>,
}

/// One cell's ending, as its result shows it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct CellRun {
    /// The last non-void value, rendered.
    pub(crate) result: Option<String>,
    pub(crate) output: String,
    pub(crate) error_output: String,
    /// The error the cell ended with.
    pub(crate) error: Option<String>,
}

/// A part of a cell's result that can differ from its recorded one.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Field {
    Result,
    Output,
    ErrorOutput,
    Error,
}

/// How one cell compared.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case", tag = "kind", content = "detail")]
pub(crate) enum Outcome {
    Match,
    /// The fields that differ (every field for a cell with no record).
    Differ(Vec<Field>),
}

/// One cell of a sequence, recorded and replayed.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub(crate) struct CellDiff {
    pub(crate) sequence: String,
    pub(crate) index: usize,
    pub(crate) code: String,
    /// The builtins the cell calls (sorted, each once).
    pub(crate) builtins: Vec<String>,
    pub(crate) outcome: Outcome,
    /// The recorded result, `None` for a cell the record does not have.
    pub(crate) expected: Option<CellRun>,
    /// What the kernel gave.
    pub(crate) got: CellRun,
}

/// Replays every sequence on the kernel and compares each cell with its
/// recorded result in `expected` (by sequence and index). It builds its own
/// async runtime, so it must not be called from one.
///
/// # Errors
/// A kernel could not be started for a sequence, or a temporary working
/// directory could not be made.
pub(crate) fn replay(
    sequences: &[Sequence],
    expected: &HashMap<(String, usize), CellRun>,
) -> anyhow::Result<Report> {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()?;
    let root = std::env::temp_dir().join(format!(
        "pa-kernel-golden-{}",
        uuid::Uuid::new_v4().simple()
    ));
    let compared = runtime.block_on(async {
        futures::stream::iter(sequences.iter().enumerate())
            .map(|(at, sequence)| compare(sequence, root.join(at.to_string()), expected))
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
    // Which builtins each cell calls, read in one sandbox, each sequence's
    // definitions seen by its later cells.
    let activation = Activation::enter()?;
    let mut usage = usage::Usage::new(&activation)?;
    let mut defined = std::collections::HashSet::new();
    let mut sequence = None;
    for cell in &mut cells {
        if sequence.as_ref() != Some(&cell.sequence) {
            defined.clear();
            sequence = Some(cell.sequence.clone());
        }
        cell.builtins = usage.builtins_called(&activation, &cell.code, &mut defined);
    }
    Ok(Report::of(cells))
}

/// One sequence on the kernel, in a fresh working directory `dir`.
async fn compare(
    sequence: &Sequence,
    dir: PathBuf,
    expected: &HashMap<(String, usize), CellRun>,
) -> anyhow::Result<Vec<CellDiff>> {
    std::fs::create_dir_all(&dir)?;
    let runs = kernel::run(&sequence.cells, &dir).await?;
    Ok(sequence
        .cells
        .iter()
        .zip(runs)
        .enumerate()
        .map(|(index, (code, got))| {
            let recorded = expected.get(&(sequence.name.clone(), index)).cloned();
            let outcome = match &recorded {
                Some(recorded) => Outcome::from_runs(recorded, &got),
                None => Outcome::Differ(vec![
                    Field::Result,
                    Field::Output,
                    Field::ErrorOutput,
                    Field::Error,
                ]),
            };
            CellDiff {
                sequence: sequence.name.clone(),
                index,
                code: code.clone(),
                // Read once every sequence ran ([`replay`]).
                builtins: Vec::new(),
                outcome,
                expected: recorded,
                got,
            }
        })
        .collect())
}

impl CellRun {
    /// The run with every printed hash's entries in one order
    /// ([`canonical`]).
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
    fn from_runs(expected: &CellRun, got: &CellRun) -> Self {
        let fields: Vec<Field> = [
            (Field::Result, expected.result == got.result),
            (Field::Output, expected.output == got.output),
            (
                Field::ErrorOutput,
                expected.error_output == got.error_output,
            ),
            (Field::Error, expected.error == got.error),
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
