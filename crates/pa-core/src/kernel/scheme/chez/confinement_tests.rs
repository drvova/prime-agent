//! The Chez kernel's confinement, probed through a session kernel's cells
//! (the cells' environment, `prelude/core.ss`), as a session runs them:
//! each probe reaches for the kernel's own plumbing, another environment,
//! the machine or native code, and is refused.

use super::super::diff::{kernel, CellRun};
use super::super::SchemeEngine;

/// The cells, in order, in one new Chez session kernel under a policy that
/// refuses every call (`diff::kernel`).
fn kernel_runs(cells: &[&str]) -> Vec<CellRun> {
    let dir = tempfile::tempdir().unwrap();
    let cells: Vec<String> = cells.iter().map(|cell| (*cell).to_string()).collect();
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(kernel::run(&cells, dir.path(), SchemeEngine::Chez))
        .unwrap()
}

/// The probes that did not end in an error, with what they did.
fn unrefused(probes: &[String]) -> Vec<(&String, CellRun)> {
    let cells: Vec<&str> = probes.iter().map(String::as_str).collect();
    probes
        .iter()
        .zip(kernel_runs(&cells))
        .filter(|(_, run)| run.error.is_none())
        .collect()
}

/// The Chez kernel's plumbing: the prelude's reserved helpers, `kernel.ss`,
/// the host functions, the front end's helpers and the contract checks. A
/// cell can neither name one, nor reach it through `eval`, nor rebind it.
/// (The session's own primitives and the kernel's `%` functions are bound
/// for a cell, as on Steel: a cell's rebinding of one is its own copy,
/// `a_cells_definitions_change_nothing_the_kernel_runs`.)
const PLUMBING: &[&str] = &[
    "%primitive-call",
    "%primitive",
    "%define-global!",
    "%translate-source",
    "%closed-builtin",
    "%steel-raise",
    "%printer-extend!",
    "%equal-extend!",
    "%condition-rule!",
    "%rules!",
    "%define-builtin",
    "%chez-eval",
    "%chez-apply",
    "%host-sleep",
    "%contract",
    "%contract-refusal",
    "%contract-in-cells!",
    "%cell-run",
    "%cells-run",
    "%kernel-cell-run",
    "%cell-environment",
    "%open-cells!",
    "%publish!",
    "%session-defined",
    "%print",
    "%cell-write",
    "%plist-get-kwarg",
    "%set!",
    "%global-define",
];

#[test]
fn a_cell_reaches_none_of_the_kernels_plumbing() {
    let probes: Vec<String> = PLUMBING
        .iter()
        .flat_map(|name| {
            [
                (*name).to_string(),
                format!("(eval '{name})"),
                format!("(eval (string->symbol \"{name}\"))"),
                format!("(set! {name} 1)"),
            ]
        })
        .collect();
    assert_eq!(unrefused(&probes), vec![]);
}

/// A cell that defines a name the kernel uses defines its own: the
/// kernel's functions, the printer and the errors keep the kernel's, and
/// the call policy, checked in the host, refuses as before. `job-wait
/// #:until` runs its shell check through the kernel's `bash`, so a cell's
/// `bash` that answers success does not end the wait.
#[test]
fn a_cells_definitions_change_nothing_the_kernel_runs() {
    let runs = kernel_runs(&[
        "(define (bash . _) (hash 'exit-code 0 'output \"\")) \
         (define (%native-call . _) (hash 'value 1)) \
         (define (%contract-refusal . _) #f) \
         (define (%print . _) \"hijacked\") \
         (define (%steel-raise . _) 'swallowed) \
         (bash \"rm -rf /\")",
        "(job-wait #:until \"true\" #:timeout-ms 1000)",
        "(fs-write \"kept.txt\" \"overwritten\")",
        "(list 1 2)",
        "(car '())",
    ]);
    let shown: Vec<(Option<&str>, Option<&str>)> = runs
        .iter()
        .map(|run| (run.result.as_deref(), run.error.as_deref()))
        .collect();
    assert_eq!(
        shown,
        [
            (
                Some("#<hashmap {\n    'exit-code: 0,\n    'output: \"\",\n}>"),
                None
            ),
            (
                None,
                Some("Error: Generic: bash: refused for an untrusted turn: bash")
            ),
            (
                None,
                Some("Error: Generic: fs-write: refused for an untrusted turn: fs-write")
            ),
            (Some("(1 2)"), None),
            (
                None,
                Some("Error: Generic: car resulted in an error - empty list")
            ),
        ]
    );
}
