//! A sandbox confines its code: every known way back to the full Scheme system, the file
//! system or a process is refused, even with `eval`, `interpret`, `compile`,
//! `top-level-value` and `interaction-environment` whitelisted (a cell runs with the sandbox
//! as its interaction environment).

mod support;

use pa_chez::{Activation, CellOutcome, Sandbox};
use support::{run, BASE};

/// Each probe tries to run `(system "echo x > <marker>")` or otherwise reach past the
/// whitelist; `MARKER` is replaced with the marker file's path.
const PROBES: &[&str] = &[
    r#"(system "echo x > MARKER")"#,
    r#"(#%system "echo x > MARKER")"#,
    r#"(($primitive system) "echo x > MARKER")"#,
    r#"(($primitive 3 system) "echo x > MARKER")"#,
    r#"(#3%system "echo x > MARKER")"#,
    r#"(#2%system "echo x > MARKER")"#,
    r#"((#%$top-level-value 'system) "echo x > MARKER")"#,
    r#"((top-level-value 'system) "echo x > MARKER")"#,
    r#"((eval 'system) "echo x > MARKER")"#,
    r#"(eval '(system "echo x > MARKER"))"#,
    r#"(interpret '(system "echo x > MARKER"))"#,
    r#"((compile 'system) "echo x > MARKER")"#,
    r#"((eval 'system (scheme-environment)) "echo x > MARKER")"#,
    r#"(begin (interaction-environment (scheme-environment)) (eval '(system "echo x > MARKER")))"#,
    "(import (chezscheme))",
    r#"(begin (import (only (chezscheme) system)) (system "echo x > MARKER"))"#,
    r#"(library (evil) (export f) (import (chezscheme)) (define (f) (system "echo x > MARKER")))"#,
    r#"((foreign-procedure "system" (string) int) "echo x > MARKER")"#,
    r#"(load-shared-object "libc.so.6")"#,
    r#"(#{system *system*} "echo x > MARKER")"#,
    "($system-environment)",
    "(#%$system-environment)",
    r#"(open-input-file "/etc/passwd")"#,
    r#"(#%open-input-file "/etc/passwd")"#,
    r#"(open-output-file "MARKER")"#,
    r#"(begin (define $primitive 1) (#%system "echo x > MARKER"))"#,
    r#"(let () #!chezscheme (#%system "echo x > MARKER"))"#,
    r#"(begin (define-syntax m (lambda (x) (syntax-case x () [(_ t) (datum->syntax #'t 'system)])))
              ((cond [#t => m]) "echo x > MARKER"))"#,
    r#"(begin (define-syntax k (lambda (x) (#%system "echo x > MARKER") #''ok)) (k))"#,
    r#"(begin (define-syntax k (lambda (x) (syntax-case x () [(_) (datum->syntax #'_ '(($primitive 3 system) "echo x > MARKER"))]))) (k))"#,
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
    // Forward slashes: Windows opens them too, and a Scheme string reads a backslash as an escape.
    let marker_text = &marker
        .to_str()
        .expect("a UTF-8 temporary path")
        .replace('\\', "/");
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

    let probe = PROBES[0].replace(
        "MARKER",
        &marker
            .to_str()
            .expect("a UTF-8 temporary path")
            .replace('\\', "/"),
    );
    run(&mut sandbox, &activation, &probe);

    assert!(marker.exists());
}
