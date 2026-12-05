//! Which builtins a cell calls.
//!
//! A builtin is an identifier the cells' environment binds before any
//! kernel code loads (`chez/open_globals.txt`), not one of the dialect's
//! special forms. A call is a list in code position whose head is that
//! name, unless the session defined the name itself at top level, in this
//! cell or an earlier one. Quoted and quasiquoted data is not code (a call
//! unquoted inside a quasiquotation is not counted). The cell is read by
//! the kernel's own reader (`usage.ss`, in a sandbox of its own).

use std::collections::{BTreeSet, HashSet};
use std::sync::LazyLock;

use pa_chez::{Activation, CellOutcome};

use super::super::chez::{write_text, written_bytes, ChezSession};

/// The cells' builtins.
static OPEN_GLOBALS: LazyLock<HashSet<&'static str>> = LazyLock::new(|| {
    include_str!("../chez/open_globals.txt")
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .collect()
});

/// A sandbox with the kernel's reader and `usage.ss`, which reads cells.
pub(super) struct Usage(ChezSession);

impl Usage {
    /// # Errors
    /// Chez could not build the sandbox.
    pub(super) fn new(activation: &Activation) -> anyhow::Result<Self> {
        Ok(Self(ChezSession::with_hosts(
            activation,
            Vec::new(),
            &[("usage.ss", include_str!("usage.ss"))],
        )?))
    }

    /// The builtins `code` calls, sorted, each once. `defined` holds the
    /// names the session defined at top level in earlier cells; this cell's
    /// are added to it. A cell the reader refuses calls nothing.
    pub(super) fn builtins_called(
        &mut self,
        activation: &Activation,
        code: &str,
        defined: &mut HashSet<String>,
    ) -> Vec<String> {
        let mut program = String::from("(%usage ");
        write_text(code, &mut program);
        program.push(')');
        let lines = match self.0.run_raw(activation, &program) {
            CellOutcome::Value(written) => written_bytes(&written).unwrap_or_default(),
            CellOutcome::Raised(_)
            | CellOutcome::HeapCapExceeded(_)
            | CellOutcome::Cancelled
            | CellOutcome::StepBudgetExhausted(_) => String::new(),
        };
        defined.extend(
            lines
                .lines()
                .filter_map(|line| line.strip_prefix("D "))
                .map(str::to_string),
        );
        lines
            .lines()
            .filter_map(|line| line.strip_prefix("C "))
            .filter(|name| OPEN_GLOBALS.contains(name) && !defined.contains(*name))
            .map(str::to_string)
            .collect::<BTreeSet<_>>()
            .into_iter()
            .collect()
    }
}
