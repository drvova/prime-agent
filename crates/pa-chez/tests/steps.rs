//! A cell's step budget ends a runaway computation as an outcome of its own, with what the cell
//! printed kept, and a limit changed while the cell runs applies to it.

mod support;

use pa_chez::{
    Activation, CancelToken, CellOutcome, CellReport, HostFunction, Sandbox, StepBudget,
};
use support::{value, BASE};

/// Timer ticks per slice in `runtime.ss`: steps are counted a slice at a time.
const SLICE: u64 = 10_000;

#[test]
fn a_runaway_cell_stops_at_its_budget_with_what_it_printed() {
    let activation = Activation::enter().expect("boot Chez");
    let mut sandbox = Sandbox::new(&activation, BASE, &[]).expect("build the sandbox");
    let budget = StepBudget::new(1_000_000);
    let cancel = CancelToken::new();

    let stopped = sandbox.run_cell(
        &activation,
        r#"(display "before") (let loop () (loop))"#,
        &cancel,
        &budget,
    );
    let used = budget.used();
    let exhausted = budget.is_exhausted();
    let next = sandbox.run_cell(&activation, "(+ 1 2)", &cancel, &budget);

    assert_eq!(
        (stopped, exhausted, next, budget.is_exhausted()),
        (
            CellReport {
                outcome: CellOutcome::StepBudgetExhausted(1_000_000),
                output: "before".to_owned(),
                error_output: String::new(),
            },
            true,
            value("3"),
            false,
        )
    );
    assert!(
        (1_000_000..=1_000_000 + SLICE).contains(&used),
        "stopped after {used} steps"
    );
}

#[test]
fn a_cell_that_raises_its_own_budget_runs_to_its_end() {
    let activation = Activation::enter().expect("boot Chez");
    let budget = StepBudget::new(100_000);
    let raised = budget.clone();
    let raise = HostFunction::new("raise-budget", move |_| {
        raised.set_limit(1_000_000_000);
        Ok(String::new())
    });
    let mut sandbox = Sandbox::new(&activation, BASE, &[raise]).expect("build the sandbox");
    let count = "(let loop ([i 0]) (if (= i 1000000) i (loop (+ i 1))))";

    let short = sandbox.run_cell(&activation, count, &CancelToken::new(), &budget);
    let raising = sandbox.run_cell(
        &activation,
        &format!(r#"(raise-budget "") {count}"#),
        &CancelToken::new(),
        &budget,
    );

    assert_eq!(
        (short.outcome, raising, budget.limit()),
        (
            CellOutcome::StepBudgetExhausted(100_000),
            value("1000000"),
            1_000_000_000
        )
    );
}

/// A cell stopped inside a procedure that sets a printer parameter for its own extent
/// (`number->string` sets `print-radix` and `print-precision`) leaves the printer as it was:
/// the next cell's value is written as before, not in the radix the stopped cell printed in.
/// Where a slice ends in the loop varies, so twenty stops land inside it.
#[test]
fn a_cell_stopped_inside_number_to_string_leaves_the_printer_as_it_was() {
    let activation = Activation::enter().expect("boot Chez");
    let mut names = BASE.to_vec();
    names.push("number->string");
    let mut sandbox = Sandbox::new(&activation, &names, &[]).expect("build the sandbox");
    let budget = StepBudget::new(1_000_000);
    let cancel = CancelToken::new();

    let runs: Vec<(CellOutcome, CellReport)> = (0..20)
        .map(|_| {
            let stopped = sandbox.run_cell(
                &activation,
                "(let loop () (number->string 255 16) (loop))",
                &cancel,
                &budget,
            );
            let next = sandbox.run_cell(&activation, "(list 3 1.5)", &cancel, &budget);
            (stopped.outcome, next)
        })
        .collect();

    assert_eq!(
        runs,
        vec![
            (
                CellOutcome::StepBudgetExhausted(1_000_000),
                value("(3 1.5)")
            );
            20
        ]
    );
}
