//! Shared by the pa-chez test binaries (each `tests/*.rs` file is its own process, so the
//! process-wide state a test changes, the heap cap or memory, stays in that test's process).

#![allow(
    dead_code,
    reason = "each test binary uses a different part of this module"
)]

use pa_chez::{Activation, CancelToken, CellOutcome, CellReport, Sandbox, StepBudget};

/// Ordinary language: binding and control forms, their auxiliary keywords, and a little data.
pub const BASE: &[&str] = &[
    "define",
    "lambda",
    "let",
    "let*",
    "letrec",
    "begin",
    "if",
    "quote",
    "set!",
    "cond",
    "case",
    "else",
    "=>",
    "when",
    "unless",
    "and",
    "or",
    "not",
    "do",
    "+",
    "-",
    "*",
    "=",
    "<",
    ">",
    "car",
    "cdr",
    "cons",
    "list",
    "null?",
    "length",
    "vector",
    "make-vector",
    "vector-ref",
    "string-append",
    "display",
    "newline",
    "guard",
    "raise",
    "error",
    "define-syntax",
    "syntax-rules",
    "syntax-case",
    "syntax",
    "datum->syntax",
    "_",
    "...",
    "quasiquote",
    "unquote",
];

/// Runs `source` with a fresh, never-cancelled token and no step budget.
pub fn run(sandbox: &mut Sandbox, activation: &Activation, source: &str) -> CellReport {
    sandbox.run_cell(
        activation,
        source,
        &CancelToken::new(),
        &StepBudget::unlimited(),
    )
}

/// The report of a cell that printed nothing and returned `written`.
pub fn value(written: &str) -> CellReport {
    CellReport {
        outcome: CellOutcome::Value(written.to_owned()),
        output: String::new(),
        error_output: String::new(),
    }
}
