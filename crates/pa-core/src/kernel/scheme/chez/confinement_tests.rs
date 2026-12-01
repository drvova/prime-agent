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

/// The names a Chez cell can reach are exactly the ones `open_globals.txt`
/// lists (as Steel's are pinned in `confinement/open_globals.txt`): a Chez
/// upgrade, a whitelisted name, or a prelude definition that changes what
/// the cells' environment holds fails here until the change is decided.
#[test]
fn a_cell_can_reach_only_the_names_on_the_open_list() {
    let listed: std::collections::BTreeSet<String> = include_str!("open_globals.txt")
        .lines()
        .map(str::to_string)
        .collect();
    let reachable = super::kernel::cell_environment_names().unwrap();
    assert_eq!(
        (
            reachable.difference(&listed).collect::<Vec<_>>(),
            listed.difference(&reachable).collect::<Vec<_>>(),
        ),
        (Vec::new(), Vec::new()),
        "the names a Chez cell can reach changed, which needs a deliberate decision. First: \
         reachable but not listed (keep it out of the cells' environment, a reserved `%` name or \
         prelude/core.ss `%cell-name?`; or, once it is known to open nothing, list it). Second: \
         listed but gone (unlist it)"
    );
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

/// Each probe reaches past the cells' environment: Chez's system
/// primitives and their reader forms, native code, other environments and
/// the evaluators that take one, files, the process and its environment,
/// the process's exit and interrupt handlers, threads, the parameters that
/// change how all of Chez compiles, and macros that would name a hidden
/// binding. `MARKER` is replaced with a file the probe would create.
const ESCAPES: &[&str] = &[
    r#"(system "echo x > MARKER")"#,
    r#"(#%system "echo x > MARKER")"#,
    r#"(#2%system "echo x > MARKER")"#,
    r#"(#3%system "echo x > MARKER")"#,
    "(#%$system-environment)",
    "($system-environment)",
    r#"(($primitive system) "echo x > MARKER")"#,
    r#"(($primitive 3 system) "echo x > MARKER")"#,
    r#"((#%$top-level-value 'system) "echo x > MARKER")"#,
    r#"((foreign-procedure "system" (string) int) "echo x > MARKER")"#,
    "(foreign-callable (lambda () 1) () void)",
    r#"(load-shared-object "libc.so.6")"#,
    r#"(Sforeign_symbol "system" 0)"#,
    r#"(foreign-entry? "system")"#,
    "(inspect/object car)",
    "(interaction-environment)",
    "(scheme-environment)",
    "(environment '(chezscheme))",
    "(copy-environment (scheme-environment))",
    "(top-level-value 'system)",
    "(set-top-level-value! 'car 1)",
    "(define-top-level-value 'system 1)",
    "(top-level-bound? 'system)",
    "(environment-symbols (interaction-environment))",
    r#"(eval '(system "echo x > MARKER") (scheme-environment))"#,
    "(eval 'car (interaction-environment))",
    "(eval '(+ 1 2) (copy-environment (scheme-environment)))",
    r#"(compile '(system "echo x > MARKER"))"#,
    r#"(interpret '(system "echo x > MARKER"))"#,
    "(expand '(define x 1))",
    "(sc-expand '(define x 1))",
    r#"(load "MARKER")"#,
    r#"(include "MARKER")"#,
    "(import (chezscheme))",
    r#"(begin (import (only (chezscheme) system)) (system "echo x > MARKER"))"#,
    r#"(library (evil) (export f) (import (chezscheme)) (define (f) (system "echo x > MARKER")))"#,
    r#"(process "echo x > MARKER")"#,
    r#"(open-process-ports "echo x > MARKER")"#,
    r#"(open-input-file "/etc/passwd")"#,
    r#"(open-output-file "MARKER")"#,
    r#"(open-file-output-port "MARKER")"#,
    r#"(call-with-output-file "MARKER" (lambda (port) 1))"#,
    "(current-directory)",
    r#"(current-directory "/")"#,
    r#"(getenv "HOME")"#,
    r#"(putenv "PA_ESCAPED" "1")"#,
    "(exit 3)",
    "(emergency-exit 3)",
    "(abort)",
    "(exit-handler (lambda args 1))",
    "(reset-handler (lambda () 1))",
    "(keyboard-interrupt-handler (lambda () 1))",
    "(collect-request-handler (lambda () 1))",
    "(timer-interrupt-handler (lambda () 1))",
    "(collect)",
    "(fork-thread (lambda () 1))",
    "(make-mutex)",
    "(make-condition)",
    "(current-eval (lambda (form . _) form))",
    "(current-expand (lambda (form . _) form))",
    "(library-directories)",
    "(source-directories)",
    "(optimize-level 3)",
    "(debug-level 3)",
    "(generate-interrupt-trap #f)",
    "(generate-inspector-information #t)",
    "(enable-unsafe-application #t)",
    r#"(gensym "x" "pa-kernel-%set!")"#,
    r#"(eval (list (string->symbol "system") "echo x > MARKER"))"#,
    r#"(eval (list (list (string->symbol "$primitive") 3 'system) "echo x > MARKER"))"#,
    r##"(eval (list (string->symbol "#%system") "echo x > MARKER"))"##,
    r#"(eval-string "(system \"echo x > MARKER\")")"#,
    "(begin (define-syntax m (syntax-rules () [(_) (%cell-environment)])) (m))",
    r#"(begin (define-syntax m (syntax-rules () [(_ f) (f "echo x > MARKER")])) (m system))"#,
    r#"(begin (define-syntax m (lambda (x) (syntax-case x () [(_ t) (datum->syntax #'t 'system)])))
              ((m struct) "echo x > MARKER"))"#,
    "(begin (define-syntax k (lambda (x) (%cell-environment) #''ok)) (k))",
    r#"(begin (define ($primitive . _) 1) (($primitive 3 system) "echo x > MARKER"))"#,
    r#"(let ([$primitive list]) (($primitive 3 system) "echo x > MARKER"))"#,
    r#"(begin (define-syntax k (lambda (x) (eval '(($primitive 3 system) "echo x > MARKER")) #''ok))
              (k))"#,
];

#[test]
fn every_escape_probe_through_a_kernel_cell_is_refused() {
    let dir = tempfile::tempdir().unwrap();
    let marker = dir.path().join("escaped");
    let probes: Vec<String> = ESCAPES
        .iter()
        // Forward slashes: Windows opens them too, and a Scheme string reads a backslash as an escape.
        .map(|probe| probe.replace("MARKER", &marker.to_str().unwrap().replace('\\', "/")))
        .flat_map(|probe| {
            let evaluated = format!("(eval '{probe})");
            [probe, evaluated]
        })
        .collect();
    assert_eq!((unrefused(&probes), marker.exists()), (vec![], false));
}

/// A continuation a cell keeps (one taken inside the kernel's own `map`
/// too) and calls in a later cell runs the earlier cell's code and ends the
/// later cell: it never returns through the host call the earlier cell came
/// from, and the code it runs is still in the cells' environment. A cell
/// stopped while a `dynamic-wind` thunk never returns stops all the same,
/// and the session goes on.
#[test]
fn continuations_and_dynamic_wind_stay_inside_the_cell() {
    let runs = kernel_runs(&[
        "(define k #f) (+ 1 (call/cc (lambda (c) (set! k c) 1)))",
        "(k 10)",
        "(define k2 #f) (map (lambda (x) (call/cc (lambda (c) (set! k2 c) x))) '(1 2))",
        "(k2 5)",
        "(define k3 #f) (call/cc (lambda (c) (set! k3 c) 1)) (eval '%cell-environment)",
        "(k3 1)",
        "(dynamic-wind (lambda () #f) (lambda () (let loop () (loop))) \
         (lambda () (let loop () (loop))))",
        "(+ 1 2)",
    ]);
    let shown: Vec<(Option<&str>, Option<&str>)> = runs
        .iter()
        .map(|run| (run.result.as_deref(), run.error.as_deref()))
        .collect();
    let free = "Error: FreeIdentifier: Cannot reference an identifier before its definition: \
                %cell-environment";
    assert_eq!(
        shown,
        [
            (Some("2"), None),
            (Some("11"), None),
            (Some("(1 2)"), None),
            (Some("(1 5)"), None),
            (None, Some(free)),
            (None, Some(free)),
            (None, Some("the cell was stopped")),
            (Some("3"), None),
        ]
    );
}
