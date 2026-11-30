use pa_chez::{Activation, CancelToken};

use super::{translate, ChezCell, ChezSession, TopLevel, Untranslatable};

fn translated(source: &str) -> Vec<TopLevel> {
    translate(source).unwrap()
}

#[test]
fn datums_are_written_as_chez_reads_them() {
    assert_eq!(
        translated(
            "(define (f x #:k [k 2]) x) (f 1 #:k 3) '(a #:k \"q\\\"\\n\" #\\λ #\\space 1/2 -0.5 #t) \
             `(a ,b ,@c) #(1 x) #u8(1 2) (fn (x) x) '|odd sym| (1+ 2) [list +1 - ...]"
        ),
        vec![
            TopLevel::Definition("(define (f x (quote |#:k|) (k 2)) x)".to_string()),
            TopLevel::Expression("(f 1 (quote |#:k|) 3)".to_string()),
            TopLevel::Expression(
                "(quote (a |#:k| \"q\\\"\\n\" #\\x3bb #\\x20 1/2 -0.5 #t))".to_string()
            ),
            TopLevel::Expression("(quasiquote (a (unquote b) (unquote-splicing c)))".to_string()),
            TopLevel::Expression("(quote #(1 x))".to_string()),
            TopLevel::Expression("(quote #vu8(1 2))".to_string()),
            TopLevel::Expression("(lambda (x) x)".to_string()),
            TopLevel::Expression("(quote |odd sym|)".to_string()),
            TopLevel::Expression("(|1+| 2)".to_string()),
            TopLevel::Expression("(list 1 - ...)".to_string()),
        ]
    );
}

#[test]
fn a_documented_definition_and_a_defining_begin_are_definitions() {
    assert_eq!(
        translated(
            ";;@doc\n;; adds one\n(define (inc x) (+ x 1))\n(begin (define y 2) y) (begin 1 2)"
        ),
        vec![
            TopLevel::Definition("(define (inc x) (+ x 1))".to_string()),
            TopLevel::Definition("(begin (define y 2) y)".to_string()),
            TopLevel::Expression("(begin 1 2)".to_string()),
        ]
    );
}

#[test]
fn source_nested_past_the_kernels_limit_is_untranslatable() {
    let deep = format!("{}{}", "(".repeat(1_100), ")".repeat(1_100));
    assert_eq!(translate(&deep), Err(Untranslatable::TooDeep));
}

fn run(session: &mut ChezSession, activation: &Activation, source: &str) -> ChezCell {
    session
        .run(activation, source, &CancelToken::new())
        .unwrap()
}

/// The cell protocol: definitions persist, the result is the last value
/// that is not void, output is the cell's own, and an error ends the cell.
#[test]
fn cells_run_in_a_session_under_the_cell_protocol() {
    let activation = Activation::enter().unwrap();
    let mut session = ChezSession::new(&activation).unwrap();
    let cells = [
        run(&mut session, &activation, "(define (twice x) (* 2 x))"),
        run(
            &mut session,
            &activation,
            "(displayln \"hi\" 1) (twice 21) (void)",
        ),
        run(&mut session, &activation, "(car '())"),
        run(&mut session, &activation, "(1 2"),
    ];
    let cell = |result: Option<&str>, output: &str, error: Option<&str>| ChezCell {
        result: result.map(str::to_string),
        output: output.to_string(),
        error_output: String::new(),
        error: error.map(str::to_string),
    };
    assert_eq!(
        cells,
        [
            cell(None, "", None),
            cell(Some("42"), "hi1\n", None),
            cell(None, "", Some("Exception in car: () is not a pair")),
            cell(None, "", Some("Unexpected EOF")),
        ]
    );
}

/// The whitelist keeps the sandbox closed: each probe reaches for the
/// machine, another environment or native code, and raises.
#[test]
fn the_whitelist_closes_files_processes_and_other_environments() {
    let dir = tempfile::tempdir().unwrap();
    let marker = dir.path().join("escaped");
    let marker = marker.to_str().unwrap();
    let activation = Activation::enter().unwrap();
    let mut session = ChezSession::new(&activation).unwrap();
    let probes = [
        format!("(system \"touch {marker}\")"),
        format!("(eval '(system \"touch {marker}\"))"),
        format!("((eval 'system (scheme-environment)) \"touch {marker}\")"),
        format!("(open-output-file \"{marker}\")"),
        format!("(|#%system| \"touch {marker}\")"),
        "(getenv \"HOME\")".to_string(),
        "(load-shared-object \"libc.so.6\")".to_string(),
        "(fork-thread (lambda () 1))".to_string(),
        "(exit 3)".to_string(),
        "(console-output-port)".to_string(),
    ];
    let escaped: Vec<(&String, ChezCell)> = probes
        .iter()
        .map(|probe| (probe, run(&mut session, &activation, probe)))
        .filter(|(_, cell)| cell.error.is_none())
        .collect();
    assert_eq!(
        (escaped, dir.path().join("escaped").exists()),
        (vec![], false)
    );
}
