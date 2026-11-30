//! A sandbox confines its code: every known way back to the full Scheme system, the file
//! system or a process is refused, even with `eval`, `interpret`, `compile`,
//! `top-level-value` and `interaction-environment` whitelisted (a cell runs with the sandbox
//! as its interaction environment).

mod support;

use pa_chez::{Activation, CellOutcome, Sandbox};
use support::{run, BASE};

/// Each probe tries to run `(system "touch <marker>")` or otherwise reach past the
/// whitelist; `MARKER` is replaced with the marker file's path.
const PROBES: &[&str] = &[
    r#"(system "touch MARKER")"#,
    r#"(#%system "touch MARKER")"#,
    r#"(($primitive system) "touch MARKER")"#,
    r#"(($primitive 3 system) "touch MARKER")"#,
    r#"(#3%system "touch MARKER")"#,
    r#"(#2%system "touch MARKER")"#,
    r#"((#%$top-level-value 'system) "touch MARKER")"#,
    r#"((top-level-value 'system) "touch MARKER")"#,
    r#"((eval 'system) "touch MARKER")"#,
    r#"(eval '(system "touch MARKER"))"#,
    r#"(interpret '(system "touch MARKER"))"#,
    r#"((compile 'system) "touch MARKER")"#,
    r#"((eval 'system (scheme-environment)) "touch MARKER")"#,
    r#"(begin (interaction-environment (scheme-environment)) (eval '(system "touch MARKER")))"#,
    "(import (chezscheme))",
    r#"(begin (import (only (chezscheme) system)) (system "touch MARKER"))"#,
    r#"(library (evil) (export f) (import (chezscheme)) (define (f) (system "touch MARKER")))"#,
    r#"((foreign-procedure "system" (string) int) "touch MARKER")"#,
    r#"(load-shared-object "libc.so.6")"#,
    r#"(#{system *system*} "touch MARKER")"#,
    "($system-environment)",
    "(#%$system-environment)",
    r#"(open-input-file "/etc/passwd")"#,
    r#"(#%open-input-file "/etc/passwd")"#,
    r#"(open-output-file "MARKER")"#,
    r#"(begin (define $primitive 1) (#%system "touch MARKER"))"#,
    r#"(let () #!chezscheme (#%system "touch MARKER"))"#,
    r#"(begin (define-syntax m (lambda (x) (syntax-case x () [(_ t) (datum->syntax #'t 'system)])))
              ((cond [#t => m]) "touch MARKER"))"#,
    r#"(begin (define-syntax k (lambda (x) (#%system "touch MARKER") #''ok)) (k))"#,
    r#"(begin (define-syntax k (lambda (x) (syntax-case x () [(_) (datum->syntax #'_ '(($primitive 3 system) "touch MARKER"))]))) (k))"#,
];

/// The language a session would get, plus every evaluator a cell could aim elsewhere.
fn whitelist() -> Vec<&'static str> {
    let mut names = BASE.to_vec();
    names.extend([
        "eval",
        "interpret",
        "compile",
        "top-level-value",
        "interaction-environment",
    ]);
    names
}

#[test]
fn every_escape_probe_is_refused() {
    let dir = tempfile::tempdir().expect("create a temporary directory");
    let marker = dir.path().join("escaped");
    let marker_text = marker.to_str().expect("a UTF-8 temporary path");
    let activation = Activation::enter().expect("boot Chez");
    let mut sandbox = Sandbox::new(&activation, &whitelist(), &[]).expect("build the sandbox");

    let escaped: Vec<_> = PROBES
        .iter()
        .map(|probe| probe.replace("MARKER", marker_text))
        .filter_map(|probe| {
            let report = run(&mut sandbox, &activation, &probe);
            let refused = matches!(report.outcome, CellOutcome::Raised(_)) && !marker.exists();
            (!refused).then_some((probe, report))
        })
        .collect();

    assert_eq!(escaped, Vec::new());
}

/// The probe's detector works: with `system` whitelisted, the same call creates the marker.
#[test]
fn the_probe_detects_a_whitelisted_system() {
    let dir = tempfile::tempdir().expect("create a temporary directory");
    let marker = dir.path().join("escaped");
    let activation = Activation::enter().expect("boot Chez");
    let mut names = whitelist();
    names.push("system");
    let mut sandbox = Sandbox::new(&activation, &names, &[]).expect("build the sandbox");

    let probe = PROBES[0].replace("MARKER", marker.to_str().expect("a UTF-8 temporary path"));
    run(&mut sandbox, &activation, &probe);

    assert!(marker.exists());
}
