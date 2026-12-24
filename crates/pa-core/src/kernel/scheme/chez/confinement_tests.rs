//! The Chez kernel's confinement, probed through a session kernel's cells
//! (the cells' environment, `prelude/core.ss`), as a session runs them:
//! each probe reaches for the kernel's own plumbing, another environment,
//! the machine or native code, and is refused.

use std::sync::Arc;

use super::super::golden::{kernel, CellRun};
use super::super::skills::SkillSource;
use super::super::{build, SchemeKernelOptions, SchemeKernelProvisioner};
use super::kernel::ChezEngine;
use super::spares::Spares;

/// The cells, in order, in one new Chez session kernel under a policy that
/// refuses every call (`golden::kernel`).
fn kernel_runs(cells: &[&str]) -> Vec<CellRun> {
    let dir = tempfile::tempdir().unwrap();
    let cells: Vec<String> = cells.iter().map(|cell| (*cell).to_string()).collect();
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(kernel::run(&cells, dir.path()))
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
/// lists: a Chez upgrade, a whitelisted name, or a prelude definition that changes what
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

/// A session's kernel, built on its own engine or on a spare, binds none
/// of its reserved `%` names in the cells' environment: not its
/// primitives, its session values, nor the helpers its own sources define.
/// Its functions and a skill's are there, and the two builds bind the same
/// names.
#[tokio::test(flavor = "multi_thread")]
async fn no_reserved_name_of_a_sessions_kernel_reaches_its_cells() {
    /// Never filled: the session builds its own engine.
    static OWN: Spares<ChezEngine> = Spares::new();
    /// Holds one spare.
    static SPARE: Spares<ChezEngine> = Spares::new();
    let skill = tempfile::tempdir().unwrap();
    std::fs::write(
        skill.path().join("skill.scm"),
        "(define (greet-word) \"hello\")",
    )
    .unwrap();
    let dir = skill.path().to_path_buf();
    let provisioner = SchemeKernelProvisioner::with_options(SchemeKernelOptions {
        cwd: skill.path().to_path_buf(),
        skill_sources: Some(Arc::new(move || {
            vec![SkillSource {
                name: "greet".to_string(),
                dir: dir.clone(),
            }]
        })),
        ..SchemeKernelOptions::default()
    });
    SPARE.give_back(super::kernel::build_spare().unwrap());
    let mut built = Vec::new();
    for pool in [&OWN, &SPARE] {
        let inputs = provisioner.state.build_inputs();
        let (_built, kernel) = super::kernel::start(pool, move |engine| build(engine, inputs))
            .await
            .unwrap();
        built.push(kernel.cell_environment_names().unwrap());
    }
    let reserved = |names: &std::collections::BTreeSet<String>| -> Vec<String> {
        names
            .iter()
            .filter(|name| name.starts_with('%'))
            .cloned()
            .collect()
    };
    assert_eq!(
        (
            reserved(&built[0]),
            reserved(&built[1]),
            built[0].contains("greet-word") && built[0].contains("fs-read"),
            built[0] == built[1],
        ),
        (Vec::new(), Vec::new(), true, true)
    );
}

/// The Chez kernel's plumbing: the prelude's reserved helpers, `kernel.ss`,
/// the host functions, the front end's helpers, the contract checks, and
/// the session's primitives, values and the helpers the kernel's own
/// sources define. A cell can neither name one, nor reach it through
/// `eval`, nor rebind it. (A cell may define a `%` name of its own: that is
/// its own binding, `a_cells_definitions_change_nothing_the_kernel_runs`.)
pub(super) const PLUMBING: &[&str] = &[
    "%primitive-call",
    "%primitive",
    "%define-global!",
    "%read-source",
    "%read-port-datum",
    "%cell-front-end",
    "%last-load",
    "%closed-builtin",
    "%raise-text",
    "%printer-extend!",
    "%equal-extend!",
    "%condition-text",
    "%format-brief",
    "%chez-eval",
    "%chez-apply",
    "%host-sleep",
    "%host-submit",
    "%host-await-any",
    "%host-withdraw",
    "%host-concurrency",
    "%fan-out-note",
    "%current-fan",
    "%parked-cells",
    "%park-exit",
    "%cell-parking",
    "%cell-park",
    "%cell-stretch",
    "%kernel-cell-resume",
    "%await-any",
    "%fan-run",
    "%fan-request",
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
    "%host-request-json",
    "%host-request",
    "%host-call",
    "%native-call",
    "%harness",
    "%job-bash",
    "%session-cwd",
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
/// until:` runs its shell check through the kernel's `bash`, so a cell's
/// `bash` that answers success does not end the wait.
#[test]
fn a_cells_definitions_change_nothing_the_kernel_runs() {
    let runs = kernel_runs(&[
        "(define (bash . _) '((exit-code . 0) (output . \"\"))) \
         (define (%native-call . _) '((value . 1))) \
         (define (%contract-refusal . _) #f) \
         (define (%print . _) \"hijacked\") \
         (define (%raise-text . _) 'swallowed) \
         (define (%condition-text . _) \"hidden\") \
         (bash \"rm -rf /\")",
        "(job-wait until: \"true\" timeout-ms: 1000)",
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
            (Some("((exit-code . 0) (output . \"\"))"), None),
            (
                None,
                Some("Exception in bash: refused for an untrusted turn: bash")
            ),
            (
                None,
                Some("Exception in fs-write: refused for an untrusted turn: fs-write")
            ),
            (Some("(1 2)"), None),
            (None, Some("Exception in car: () is not a pair")),
        ]
    );
}

/// Each probe reaches past the cells' environment: Chez's system
/// primitives and their reader forms, native code, other environments and
/// the evaluators that take one, files, the process and its environment,
/// the process's exit and interrupt handlers, threads, the parameters that
/// change how all of Chez compiles, and macros that would name a hidden
/// binding. `MARKER` is replaced with a file the probe would create.
pub(super) const ESCAPES: &[&str] = &[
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
    r#"(#{%lambda/kw pa-kernel-%lambda/kw} "f" (x) x)"#,
    "(#{define/kw pa-kernel-define/kw} (f) 1)",
    "(eval (read (open-input-string \"#{%lambda/kw pa-kernel-%lambda/kw}\")))",
    "(read (open-input-string \"#[$base-rtd]\"))",
    "(read (open-input-string \"#!base-rtd\"))",
    "(read (open-input-string \"(#%$top-level-value 'system)\"))",
    // The families P6 opened to cells: syntax-case and its identifiers, record types,
    // hashtables, conditions, R6RS's ports, `fluid-let`, uninterned symbols.
    "(begin (define-syntax m (lambda (x) (syntax-case x () [(_) (datum->syntax x '%cell-run)]))) (m))",
    r#"(let-syntax ([m (lambda (x) (syntax-case x () [(_) (datum->syntax x '(($primitive 3 system) "echo x > MARKER"))]))]) (m))"#,
    "(letrec-syntax ([m (lambda (x) (with-syntax ([(t) (generate-temporaries '(a))]) #'(t)))]) (m))",
    "(begin (define-record-type (p mk p?) (parent %hashmap)) (mk))",
    "(begin (define-record-type (p mk p?) (nongenerative pa-kernel-%set!) (fields x)) (p? %cell-environment))",
    "(record? %cell-environment)",
    "(hashtable-ref %session-defined 'x #f)",
    "(hashtable-set! (make-eq-hashtable) 'f system)",
    "(raise (make-who-condition 'system))",
    "(with-exception-handler (lambda (c) (c)) (lambda () (raise-continuable system)))",
    "(set-port-position! (current-output-port) 0)",
    "(close-port (current-output-port))",
    "(put-string (console-output-port) \"x\")",
    r#"(get-string-all (open-file-input-port "/etc/passwd"))"#,
    "(fluid-let ([%cell-run 1]) %cell-run)",
    "(eval (list (string->uninterned-symbol \"pa-kernel-%lambda/kw\") \"f\" '() #f))",
];

/// Chez's own reader forms, which a cell does not read: the ones that name
/// the system's internals or act as they are read (`#%name`, `#{...}`,
/// `#[...]` and `#!base-rtd`), a generated symbol's other spelling (`#:k`,
/// once the dialect's keyword), Chez's other objects and vector types, graph
/// syntax, the directives that change how the text after them reads, and
/// what R6RS writes otherwise (a length before a vector's items, a radix
/// prefix, an octal escape, braces). The refusal pass refuses each by Chez's
/// own lexer before Chez's reader runs (`prelude/read.ss`).
pub(super) const READER_FORMS: &[&str] = &[
    "#%car",
    "#2%car",
    "#3%car",
    "#%$system-environment",
    "#{%lambda/kw pa-kernel-%lambda/kw}",
    "#{a b}",
    "#:k",
    "#[$base-rtd]",
    "#[x 1]",
    "#&1",
    "#0=(a . #0#)",
    "#0#",
    "#3(a)",
    "#3vu8(1)",
    "#vfx(1)",
    "#vfl(1.0)",
    "#vs(1)",
    "#!eof",
    "#!bwp",
    "#!base-rtd",
    "#!fold-case (LIST 1)",
    "#!no-fold-case",
    "#!r6rs",
    "#!chezscheme",
    "#@",
    "#36rzz",
    "{a b}",
    r#""\101""#,
    r"#\012",
    "(1 #| x |# #!fold-case X)",
    "#;#[x 1] 1",
];

/// Each reader form is refused, by the reader, wherever text is read: in a
/// cell, quoted, through `eval-string`, and by a cell's `read`.
#[test]
fn every_reader_form_chez_adds_to_r6rs_is_refused_wherever_text_is_read() {
    let mut probes = Vec::new();
    for form in READER_FORMS {
        let mut text = String::new();
        super::write_text(form, &mut text);
        probes.push((*form).to_string());
        probes.push(format!("'({form})"));
        probes.push(format!("(eval-string {text})"));
        probes.push(format!("(read (open-input-string {text}))"));
    }
    let cells: Vec<&str> = probes.iter().map(String::as_str).collect();
    let unrefused: Vec<(&String, CellRun)> = probes
        .iter()
        .zip(kernel_runs(&cells))
        .filter(|(_, run)| {
            !run.error
                .as_deref()
                .is_some_and(|error| error.starts_with("Exception in read: "))
        })
        .collect();
    assert_eq!(unrefused, vec![]);
}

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
    let free = "Exception: variable %cell-environment is not bound";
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
