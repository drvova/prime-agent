use pa_chez::{Activation, CancelToken, CellOutcome, StepBudget};

use super::{write_text, written_bytes, ChezCell, ChezSession, Dialect};

/// What the front end makes of `source` read as `dialect` writes it
/// (`prelude/scope.ss` `%cell-front-end`), in a new session's own
/// environment: each form as Chez writes it, with the front end's helper
/// gensyms (`#{%lambda/kw pa-kernel-%lambda/kw}`) written by their pretty
/// names, then each reference (`name head ...`), the names defined and the
/// macros defined, each a line; or the error that refused it.
fn front_end(source: &str, dialect: Dialect) -> Result<Vec<String>, String> {
    let activation = Activation::enter().unwrap();
    let mut session = ChezSession::new(&activation).unwrap();
    let mut program = String::from(
        "(guard (c [#t (string->utf8 (string-append \"E\" (%condition-text c)))]) \
           (let*-values ([(datums) (%read-source ",
    );
    write_text(source, &mut program);
    program.push_str(match dialect {
        Dialect::Kernel => {
            ")] [(forms references defines macros contracts) (%cell-front-end datums #t)])"
        }
        Dialect::Cell => {
            ")] [(forms references defines macros contracts) (%cell-front-end datums #f)])"
        }
    });
    program.push_str(
        " (string->utf8 (call-with-string-output-port (lambda (port) \
             (define (line value) (%chez-write value port) (%chez-newline port)) \
             (%chez-for-each line forms) \
             (%chez-for-each line references) \
             (line defines) (line macros))))))",
    );
    let written = match session.run_raw(&activation, &program) {
        CellOutcome::Value(written) => written_bytes(&written).unwrap(),
        other => panic!("the front end did not answer: {other:?}"),
    };
    if let Some(error) = written.strip_prefix('E') {
        return Err(error.to_string());
    }
    Ok(written
        .lines()
        .map(|line| {
            let mut line = line.to_string();
            while let Some(at) = line.find("#{") {
                let end = at + line[at..].find('}').unwrap();
                let pretty = line[at + 2..end].split(' ').next().unwrap().to_string();
                line.replace_range(at..=end, &pretty);
            }
            line
        })
        .collect())
}

/// A cell reads as Chez reads it, and a keyword in code is the symbol the
/// kernel holds it as (`#:k`, which Chez writes `\x23;:k`), quoted.
#[test]
fn a_cell_is_read_as_chez_reads_it() {
    assert_eq!(
        front_end(
            "(f 1 k: 3) '(a k: \"q\\\"\\n\" #\\λ #\\space 1/2 -0.5 #t) \
             `(a ,b ,@c) #(1 x) #vu8(1 2) '|odd sym| (1+ 2) [list +1 -] '(x ...)",
            Dialect::Cell
        ),
        Ok(vec![
            "(f 1 (quote \\x23;:k) 3)".to_string(),
            "(quote (a k: \"q\\\"\\n\" #\\λ #\\space 1/2 -0.5 #t))".to_string(),
            "(quasiquote (a (unquote b) (unquote-splicing c)))".to_string(),
            "(quote #(1 x))".to_string(),
            "(quote #vu8(1 2))".to_string(),
            "(quote odd\\x20;sym)".to_string(),
            "(\\x31;+ 2)".to_string(),
            "(list 1 -)".to_string(),
            "(quote (x ...))".to_string(),
            "(f)".to_string(),
            "(b)".to_string(),
            "(c)".to_string(),
            "(\\x31;+)".to_string(),
            "(- list)".to_string(),
            "(list)".to_string(),
            "()".to_string(),
            "()".to_string(),
        ])
    );
}

/// In a kernel or skill source, keyword and optional parameters are handed
/// to `%lambda/kw` (a keyword as its symbol, a default as code), which
/// lowers them as Steel's expander did, and a `define/kw` is the macro's own;
/// in a cell they stay in the parameter list, a keyword quoted, for Chez to
/// refuse. `set!` is Chez's; a `...` outside a macro is refused before
/// anything runs.
#[test]
fn keyword_parameters_are_lowered_in_kernel_sources_only() {
    let source = "(define (f x k: [k (+ 1 1)] [y 1]) (list x k y)) (lambda (z: z) z) \
                  (set! x 1) (define (g . rest) rest)";
    assert_eq!(
        (
            front_end(source, Dialect::Kernel).map(|lines| lines[..4].to_vec()),
            front_end(source, Dialect::Cell).map(|lines| lines[..2].to_vec()),
            front_end(
                "(define/kw (fs-read path start: [start (void)] . more) more)",
                Dialect::Kernel
            )
            .map(|lines| lines[..1].to_vec()),
            front_end("(list x ...)", Dialect::Cell),
            front_end("(lambda (a k:) a)", Dialect::Kernel),
        ),
        (
            Ok(vec![
                "(define f (%lambda/kw \"f\" (x \\x23;:k (k (+ 1 1)) (y 1)) (list x k y)))"
                    .to_string(),
                "(%lambda/kw \"anonymous function\" (\\x23;:z z) z)".to_string(),
                "(set! x 1)".to_string(),
                "(define g (lambda rest rest))".to_string(),
            ]),
            Ok(vec![
                "(define f (lambda (x (quote \\x23;:k) (k (+ 1 1)) (y 1)) (list x k y)))"
                    .to_string(),
                "(lambda ((quote \\x23;:z) z) z)".to_string(),
            ]),
            Ok(vec![
                "(define/kw (fs-read path \\x23;:start (start (void)) . more) more)".to_string()
            ]),
            Err("Exception: misplaced aux keyword ...".to_string()),
            Err("Exception: invalid syntax: keyword arg missing variable name: k:".to_string()),
        )
    );
}

/// What a cell references for the free-identifier check: names no form
/// around binds, arguments before the function as Steel compiled a call,
/// with the heads around each.
#[test]
fn a_cells_free_references_are_read_with_the_heads_around_them() {
    let lines = front_end(
        "(define (f a k: [k dflt]) (g a k b)) (let loop ([x 1]) (loop x)) '(q r) `(,u v) \
         (define-record-type pt (fields x)) (pt-x (my-macro z)) (define-syntax my-macro (syntax-rules () [(_ e) e]))",
        Dialect::Cell,
    )
    .unwrap();
    assert_eq!(
        lines[lines.len() - 7..],
        [
            "(dflt)",
            "(b g)",
            "(g)",
            "(u)",
            "(z pt-x my-macro)",
            "(f pt make-pt pt? pt-x)",
            "(my-macro)",
        ]
    );
}

/// Text nested past the kernel's limit is refused by the reader's refusal
/// pass, before Chez's recursive reader sees it.
#[test]
fn source_nested_past_the_kernels_limit_is_refused_before_it_is_read() {
    let deep = format!("{}{}", "(".repeat(1_100), ")".repeat(1_100));
    assert_eq!(
        session_runs(&[&deep]),
        [cell(
            None,
            "",
            Some(
                "Exception: the code is nested deeper than 1000 levels, which the kernel does \
                 not compile: build a deeply nested value with a loop instead of writing it out"
            )
        )]
    );
}

fn run(session: &mut ChezSession, activation: &Activation, source: &str) -> ChezCell {
    session.run(activation, source, &CancelToken::new())
}

/// The cells, in order, in one new session.
fn session_runs(cells: &[&str]) -> Vec<ChezCell> {
    let activation = Activation::enter().unwrap();
    let mut session = ChezSession::new(&activation).unwrap();
    cells
        .iter()
        .map(|cell| run(&mut session, &activation, cell))
        .collect()
}

/// The cells, in order, in one new session's own environment, where the
/// kernel's sources run (its reserved names in reach): never a cell's.
fn kernel_environment_runs(cells: &[&str]) -> Vec<ChezCell> {
    let activation = Activation::enter().unwrap();
    let mut session = ChezSession::new(&activation).unwrap();
    cells
        .iter()
        .map(|cell| {
            session.run_as(
                &activation,
                cell,
                &CancelToken::new(),
                &StepBudget::unlimited(),
                "%cell-run",
                Dialect::Kernel,
            )
        })
        .collect()
}

fn cell(result: Option<&str>, output: &str, error: Option<&str>) -> ChezCell {
    ChezCell {
        result: result.map(str::to_string),
        output: output.to_string(),
        error_output: String::new(),
        error: error.map(str::to_string),
    }
}

/// The cell protocol: definitions persist, the result is the last value
/// that is not void, output is the cell's own, and an error ends the cell
/// with what it printed kept.
#[test]
fn cells_run_in_a_session_under_the_cell_protocol() {
    assert_eq!(
        session_runs(&[
            "(define (twice x) (* 2 x))",
            "(display \"hi\") (newline) (twice 21) (void)",
            "(begin (define kept 1) kept)",
            "(display \"before\") (newline) (car '()) (display \"after\")",
            "(1 2",
        ]),
        [
            cell(None, "", None),
            cell(Some("42"), "hi\n", None),
            cell(Some("1"), "", None),
            cell(None, "before\n", Some("Exception in car: () is not a pair")),
            cell(
                None,
                "",
                Some("Exception in read: unexpected end-of-file reading list at line 1, char 1")
            ),
        ]
    );
}

// The expected results below are Steel's, for the same cells.

/// Values print as Chez's `write` and `display` show them, a keyword as
/// `name:`.
#[test]
fn values_print_as_chez_writes_them() {
    assert_eq!(
        session_runs(&[
            r#"(list #t #f 'sym kw: 'kw: "q\"\n\t" #\a #\space #\x300 (string->symbol "a b"))"#,
            "(list 1 7/2 1.0 0.1 1e21 1e-5 123456789.123 1.2345678901234567e16 (/ 0. 0.) \
             (/ -1. 0.) (expt 2 70) (sqrt -4.0))",
            r#"(list (cons 1 2) (cons 1 (cons 2 3)) (vector 1 "a") #vu8(1 255) (box "s") (void) '())"#,
            "(list car (lambda (x) x) values error)",
            r#"(display (list "a" #\b 'c 1.5 (cons 1 (cons 2 3)) (box "s") #t))"#,
            r#"(display "a") (newline) (write "w") (newline) (display (guard (e [#t e]) (error 'f "x")))"#,
            r#"(define-record-type pt (fields x (mutable y))) (list (make-pt 1 "a") (make-pt 'b '(2)))"#,
        ]),
        [
            cell(
                Some("(#t #f sym kw: kw: \"q\\\"\\n\\t\" #\\a #\\space #\\\u{300} a\\x20;b)"),
                "",
                None
            ),
            cell(
                Some(
                    "(1 7/2 1.0 0.1 1e21 1e-5 123456789.123 1.2345678901234568e16 +nan.0 -inf.0 \
                     1180591620717411303424 0.0+2.0i)"
                ),
                "",
                None
            ),
            cell(
                Some(r#"((1 . 2) (1 2 . 3) #(1 "a") #vu8(1 255) #&"s" #<void> ())"#),
                "",
                None
            ),
            cell(
                Some("(#<procedure car> #<procedure> #<procedure values> #<procedure error>)"),
                "",
                None
            ),
            cell(None, "(a b c 1.5 (1 2 . 3) #&s #t)", None),
            cell(None, "a\n\"w\"\nException in f: x", None),
            cell(Some(r#"(#[pt 1 "a"] #[pt b (2)])"#), "", None),
        ]
    );
}

/// Errors render as Chez's REPL renders them (`display-condition`):
/// `error`'s who, message and irritants (an R7RS-style call as Chez answers it), the
/// condition `guard` hands over and its message, Chez's own
/// conditions, a free identifier anywhere in the cell before anything runs,
/// and the errors the front end raises. In the kernel's own
/// environment, whose sources raise a native's error with `%native-raise`.
#[test]
fn errors_render_as_chez_renders_them() {
    assert_eq!(
        kernel_environment_runs(&[
            r#"(error "why" 42 "s" (list 1 "t"))"#,
            r#"(error 'who "msg" 1)"#,
            r#"(guard (e [#t (list (%condition-message-text e) (%to-string e) (condition? e))]) (error 'f "boom ~s" 1))"#,
            "(guard (e [#t (%to-string e)]) (car 1 2))",
            r#"(%displayln "before") (+ 1 "x") (%displayln "after")"#,
            r#"(%displayln "never") (define (later) (also-undefined)) 1"#,
            "(raise 'oops)",
            "((lambda (a) a))",
            "(5)",
            "(vector-ref (vector 1 2) 9)",
            r#"(substring "hello" 3 10)"#,
            "(/ 1 0)",
            r#"(%native-raise "fs-read: no such file")"#,
            "(%hash 'a 1 ...)",
            "(error 'deep \"at\" (list 1 2 3 4 5 6 7 8) '(1 (2 (3 (4)))))",
        ]),
        [
            cell(
                None,
                "",
                Some(
                    r#"Exception in error: invalid message argument 42 (who = "why", irritants = ("s" (1 "t")))"#
                )
            ),
            cell(None, "", Some("Exception in who: msg with irritant 1")),
            cell(
                Some(r#"("boom ~s with irritant 1" "Exception in f: boom ~s with irritant 1" #t)"#),
                "",
                None
            ),
            cell(
                Some(r#""Exception: incorrect argument count in call (car 1 2)""#),
                "",
                None
            ),
            cell(
                None,
                "before\n",
                Some(r#"Exception in +: "x" is not a number"#)
            ),
            cell(
                None,
                "",
                Some("Exception: variable also-undefined is not bound")
            ),
            cell(
                None,
                "",
                Some("Exception occurred with non-condition value oops")
            ),
            cell(
                None,
                "",
                Some("Exception: incorrect argument count in call ((lambda (a) a))")
            ),
            cell(
                None,
                "",
                Some("Exception: attempt to apply non-procedure 5")
            ),
            cell(
                None,
                "",
                Some("Exception in vector-ref: 9 is not a valid index for #(1 2)")
            ),
            cell(
                None,
                "",
                Some(
                    r#"Exception in substring: 3 and 10 are not valid start/end indices for "hello""#
                )
            ),
            cell(None, "", Some("Exception in /: undefined for 0")),
            cell(None, "", Some("Exception in fs-read: no such file")),
            cell(None, "", Some("Exception: misplaced aux keyword ...")),
            cell(
                None,
                "",
                Some("Exception in deep: at with irritants ((1 2 3 4 5 6 ...) (1 (2 (...))))")
            ),
        ]
    );
}

/// Definitions: a cell's own `define` and `lambda` take R6RS's parameters
/// only, so Chez refuses a keyword or a default there; Chez's
/// `define-values` over multiple values, `set!` returning no value, `(void)`
/// and `void` the procedure, a quoted keyword being a symbol, and no curried
/// `define`.
#[test]
fn definitions_and_values_follow_chez() {
    assert_eq!(
        session_runs(&[
            r#"(define (greet name greeting: [greeting "hi"]) greeting)"#,
            "((lambda (a [b 1]) b) 4)",
            "(define-values (q r) (values 1 2)) (list q r (values 3) (call-with-values (lambda () (values 1 2)) +))",
            "(define x 5) (set! x 6)",
            "(list x (void) (eq? (void) (void)) (procedure? void))",
            "(list 'start: (eq? 'start: start:))",
            "(define ((curried a) b) (list a b))",
        ]),
        [
            cell(None, "", Some("Exception: invalid parameter list in")),
            cell(None, "", Some("Exception: invalid parameter list in")),
            cell(Some("(1 2 3 3)"), "", None),
            cell(None, "", None),
            cell(Some("(6 #<void> #t #t)"), "", None),
            cell(Some("(start: #f)"), "", None),
            cell(None, "", Some("Exception: invalid syntax")),
        ]
    );
}

/// A kernel source's (or a skill's) `define` and `lambda` take keyword and
/// optional parameters, bound as Steel bound them.
#[test]
fn a_kernel_sources_keyword_and_optional_parameters_bind_as_steel_bound_them() {
    assert_eq!(
        kernel_environment_runs(&[
            r#"(define (greet name greeting: [greeting "hi"] punct: punct) (string-append greeting " " name punct))"#,
            r#"(list (greet "bo" punct: "!") (greet "bo" punct: "." greeting: "yo" ))"#,
            r#"(greet "bo" nope: 1 greeting: "yo")"#,
            r#"(greet "bo" punct:)"#,
            "(define (opt a [b 10] [c 20]) (list a b c)) (list (opt 1) (opt 1 2) (opt 1 'sym) (opt 1 2 3))",
            "((lambda (z: [z 1]) z) 4)",
            "(define (rest-kw a k: [k 1] . more) (list a k more)) (list (rest-kw 1) (rest-kw 1 k: 5 6 7))",
        ]),
        [
            cell(None, "", None),
            cell(Some(r#"("hi bo!" "yo bo.")"#), "", None),
            cell(None, "", Some("Exception in greet: keyword punct: is required")),
            cell(
                None,
                "",
                Some("Exception: incorrect number of arguments to greet")
            ),
            cell(Some("((1 10 20) (1 2 20) (1 10 20) (1 2 3))"), "", None),
            cell(
                None,
                "",
                Some("Exception: incorrect number of arguments to anonymous function")
            ),
            cell(Some("((1 1 ()) (1 5 (6 7)))"), "", None),
        ]
    );
}

/// `define/kw` defines a function with keyword and optional parameters in
/// a kernel source, as the source's `define` with them does; a cell cannot
/// name it.
#[test]
fn define_kw_is_the_kernels_own() {
    assert_eq!(
        (
            kernel_environment_runs(&[
                "(define/kw (f a k: [k 1] [b 2] . more) (list a k b more)) \
                 (list (f 0) (f 0 k: 5 6 7 8))",
                "(define/kw (g need: need) need) (g other: 1)",
            ]),
            session_runs(&["(define/kw (f a) a)"]),
        ),
        (
            vec![
                cell(Some("((0 1 2 ()) (0 5 6 (7 8)))"), "", None),
                cell(None, "", Some("Exception in g: keyword need: is required")),
            ],
            vec![cell(
                None,
                "",
                Some("Exception: variable define/kw is not bound")
            )],
        )
    );
}

/// The whitelist keeps the sandbox closed: each probe reaches for the
/// machine, another environment or native code, and raises. Each also runs
/// through `eval`, which the free-identifier check does not read, so it
/// reaches the sandbox itself.
#[test]
fn the_whitelist_closes_files_processes_and_other_environments() {
    let dir = tempfile::tempdir().unwrap();
    let marker = dir.path().join("escaped");
    // Forward slashes: Windows opens them too, and a Scheme string reads a backslash as an escape.
    let marker = marker.to_str().unwrap().replace('\\', "/");
    let activation = Activation::enter().unwrap();
    let mut session = ChezSession::new(&activation).unwrap();
    let probes = [
        format!("(system \"echo x > {marker}\")"),
        format!("((eval 'system (scheme-environment)) \"echo x > {marker}\")"),
        format!("(open-output-file \"{marker}\")"),
        format!("(|#%system| \"echo x > {marker}\")"),
        "(getenv \"HOME\")".to_string(),
        "(load-shared-object \"libc.so.6\")".to_string(),
        "(fork-thread (lambda () 1))".to_string(),
        "(exit 3)".to_string(),
        "(console-output-port)".to_string(),
    ];
    let probes: Vec<String> = probes
        .iter()
        .flat_map(|probe| [probe.clone(), format!("(eval '{probe})")])
        .collect();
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

/// `time/sleep-ms` waits in the host and ends with its cell: a stopped cell
/// does not sleep out its count.
#[test]
fn a_sleeping_cell_stops_when_it_is_stopped() {
    let activation = Activation::enter().unwrap();
    let mut session = ChezSession::new(&activation).unwrap();
    let cancel = CancelToken::new();
    let stopper = cancel.clone();
    let stopping = std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(100));
        stopper.cancel();
    });
    let started = std::time::Instant::now();
    let ended = session.run(&activation, "(time/sleep-ms 60000) 'woke", &cancel);
    stopping.join().unwrap();
    assert_eq!(
        (
            ended,
            started.elapsed() < std::time::Duration::from_secs(10)
        ),
        (cell(None, "", Some("the cell was stopped")), true)
    );
}

/// A call's arguments are evaluated left to right, as Steel evaluates them,
/// wherever the call stands: at the top level, in a body, in another call's
/// arguments, in a binding or a clause, in what a cell's own macro or a
/// special form (`do`, a `let`'s bindings) expands to, and in `eval`. A
/// form's own order is its own.
#[test]
fn a_calls_arguments_are_evaluated_left_to_right() {
    let printed: Vec<String> = session_runs(&[
        "(list (display 1) (display 2) (display 3))",
        "(define (f . xs) xs) (f (display 1) 'q (display 2) (begin (display 3) 3))",
        "(list 'a (display 1) 'b (display 2))",
        "(define (g) (list (display 1) (list (display 2) (display 3)) (display 4))) (g)",
        "(let ([x (list (display 1) (display 2))]) (cond [#t (list (display 3) (display 4))]))",
        "(let loop ([i 0]) (when (< i 2) (list (display i) (display (+ i 5))) (loop (+ i 1))))",
        "(case 1 [(1) (vector (display 1) (display 2))])",
        "(when #t (display 1) (display 2))",
        "(define-syntax both (syntax-rules () [(_ a b) (list a b)])) \
         (both (display 1) (display 2))",
        "(do ([i 0 (+ i 1)]) ((= i 2)) (list (display i) (display (+ i 5))))",
        "(let ([a (display 1)] [b (display 2)]) a)",
        "((lambda args args) (display 1) (display 2))",
        "(eval '(list (display 1) (display 2)))",
    ])
    .into_iter()
    .map(|cell| cell.error.unwrap_or(cell.output))
    .collect();
    assert_eq!(
        printed,
        ["123", "123", "12", "1234", "1234", "0516", "12", "12", "12", "0516", "12", "12", "12"]
            .map(str::to_string)
    );
}

/// The kernel API's JSON (`prelude/json.ss`): an object reads as an alist in
/// its keys' order, a later duplicate key's value in the first one's place,
/// `{}` as '() and null as the symbol `null`; written back, a list of pairs
/// keyed by symbols (or strings, with a value that is not a list) is an
/// object (a key's first value kept), rows that start with a string, '() and
/// a vector arrays.
#[test]
fn the_api_codec_reads_objects_as_alists_and_writes_them_back() {
    assert_eq!(
        kernel_environment_runs(&[
            r#"(%json-decode "{\"a\":\"x\",\"b\":null,\"a\":\"y\",\"c\":{},\"d\":[{\"e\":true},[]]}")"#,
            r#"(%json-encode '((a . 1) ("a" . 2) (b . null) (c) (d . #(("x" 1))) (e (f . #t))))"#,
            r#"(%json-encode '(("x" 1) ("y" 2)))"#,
            "(%json-encode '((a 1) 2))",
        ]),
        [
            cell(
                Some(r#"((a . "y") (b . null) (c) (d ((e . #t)) ()))"#),
                "",
                None
            ),
            cell(
                Some(r#""{\"a\":1,\"b\":null,\"c\":[],\"d\":[[\"x\",1]],\"e\":{\"f\":true}}""#),
                "",
                None
            ),
            cell(Some(r#""[[\"x\",1],[\"y\",2]]""#), "", None),
            cell(Some(r#""[[\"a\",1],2]""#), "", None),
        ]
    );
}

/// Every whitelisted procedure that allocates by a count, a size hint, an
/// exponent, a shift, or a length or exponent in text it reads refuses a
/// request just past its bound (and a negative count) before Chez
/// allocates, as a cell reaches it (`prelude/checks.ss`). Each request is
/// just past the bound, so a guard that went missing shows as a value here,
/// not as the end of the process. What the same procedures are for still
/// works.
#[test]
fn every_amplifier_refuses_an_oversized_request() {
    const TOO_MANY: &str = "Exception: the count is over 16777216";
    const NEGATIVE: &str = "Exception: the count is negative";
    const TOO_BIG: &str = "Exception: the number is over 16777216 bits";
    // The refusal's opening words, or what the cell gave instead.
    let refusal = |cell: &ChezCell| -> String {
        match &cell.error {
            Some(error) => [TOO_MANY, NEGATIVE, TOO_BIG]
                .into_iter()
                .find(|refused| error.starts_with(refused))
                .unwrap_or(error)
                .to_string(),
            None => format!("value {:?}", cell.result),
        }
    };
    let requests = [
        ("(make-vector 16777217 0)", TOO_MANY),
        ("(make-vector -1 0)", NEGATIVE),
        ("(make-string 16777217 #\\a)", TOO_MANY),
        ("(make-bytevector 16777217 0)", TOO_MANY),
        ("(expt 2 16777217)", TOO_BIG),
        ("(expt 2 -16777217)", TOO_BIG),
        ("(string->number \"#e1e5100000\")", TOO_BIG),
        ("(read (open-input-string \"#16777217(0)\"))", TOO_MANY),
        ("(make-list 16777217 0)", TOO_MANY),
        ("(make-list -1 0)", NEGATIVE),
        ("(iota 16777217)", TOO_MANY),
        ("(make-eq-hashtable 16777217)", TOO_MANY),
        ("(make-eqv-hashtable -1)", NEGATIVE),
        ("(make-hashtable equal-hash equal? 16777217)", TOO_MANY),
        ("(bitwise-arithmetic-shift 1 16777216)", TOO_BIG),
        ("(bitwise-arithmetic-shift-left 1 16777216)", TOO_BIG),
        ("(bitwise-arithmetic-shift-right 1 -16777216)", TOO_BIG),
    ];
    let cells: Vec<&str> = requests.iter().map(|(code, _)| *code).collect();
    let seen: Vec<(&str, String)> = cells
        .iter()
        .copied()
        .zip(session_runs(&cells).iter().map(refusal))
        .collect();
    let expected: Vec<(&str, String)> = requests
        .iter()
        .map(|(code, error)| (*code, (*error).to_string()))
        .collect();
    assert_eq!(seen, expected);
    assert_eq!(
        session_runs(&[
            "(list (make-list 2 0) (iota 3) (hashtable-size (make-eq-hashtable 10)) \
             (bitwise-arithmetic-shift 1 3) (bitwise-arithmetic-shift-right 8 1))"
        ]),
        [cell(Some("((0 0) (0 1 2) 0 8 4)"), "", None)]
    );
}
