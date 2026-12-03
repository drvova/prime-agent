//! A cell that never ends stops promptly once its token is cancelled, whatever it runs then,
//! and its sandbox stays usable.

mod support;

use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

use pa_chez::{
    Activation, CancelToken, CellOutcome, CellReport, HostFunction, Sandbox, StepBudget,
};
use support::{run, value, BASE};

/// Generous bound on the stop latency (it is about 0.1 ms) for a loaded CI machine.
const STOP_BOUND: Duration = Duration::from_millis(500);

/// The language of these cells: `BASE` with `dynamic-wind` and `call/cc`.
fn whitelist() -> Vec<&'static str> {
    let mut names = BASE.to_vec();
    names.extend(["dynamic-wind", "call/cc"]);
    names
}

/// Runs `source`, which calls `(started "")` once it is running, cancels it then, and
/// returns how it ended, what `(+ 1 2)` gives in the same sandbox after it, and how long the
/// stop took.
fn cancelled_once_started(source: &'static str) -> (CellReport, CellReport, Duration) {
    let (started_tx, started_rx) = mpsc::channel();
    let started = HostFunction::new("started", move |_| {
        started_tx.send(()).expect("the test is waiting");
        Ok(String::new())
    });
    let token = CancelToken::new();
    let cell_token = token.clone();
    let (done_tx, done_rx) = mpsc::channel();
    let worker = thread::spawn(move || {
        let activation = Activation::enter().expect("boot Chez");
        let mut sandbox =
            Sandbox::new(&activation, &whitelist(), &[started]).expect("build the sandbox");
        let stopped = sandbox.run_cell(&activation, source, &cell_token, &StepBudget::unlimited());
        done_tx.send(Instant::now()).expect("the test is waiting");
        let next = run(&mut sandbox, &activation, "(+ 1 2)");
        (stopped, next)
    });

    started_rx.recv().expect("the cell started");
    let cancelled_at = Instant::now();
    token.cancel();
    let stopped_at = done_rx.recv().expect("the cell stopped");
    let (stopped, next) = worker.join().expect("the worker thread finished");
    (stopped, next, stopped_at.duration_since(cancelled_at))
}

fn cancelled(output: &str) -> CellReport {
    CellReport {
        outcome: CellOutcome::Cancelled,
        output: output.to_owned(),
        error_output: String::new(),
    }
}

#[test]
fn an_infinite_loop_stops_when_cancelled() {
    let (stopped, next, latency) =
        cancelled_once_started(r#"(display "before") (started "") (let loop () (loop))"#);
    assert_eq!((stopped, next), (cancelled("before"), value("3")));
    assert!(latency < STOP_BOUND, "stopped {latency:?} after the cancel");
}

/// A stop does not run the cell's `after` thunks, so one that never returns keeps no
/// stopped cell; and a slice boundary is not a way out of the `dynamic-wind`, so its
/// `before` thunk ran once.
#[test]
fn a_cell_stops_inside_a_dynamic_wind_whose_after_thunk_never_returns() {
    let (stopped, next, latency) = cancelled_once_started(
        r#"(dynamic-wind (lambda () (display "in"))
                         (lambda () (started "") (let loop () (loop)))
                         (lambda () (let loop () (loop))))"#,
    );
    assert_eq!((stopped, next), (cancelled("in"), value("3")));
    assert!(latency < STOP_BOUND, "stopped {latency:?} after the cancel");
}

/// A cell's `dynamic-wind` thunks run once each however many slices its body takes, and a
/// continuation an earlier cell kept, called again in a later one, ends in the later one.
#[test]
fn slices_leave_a_cells_dynamic_extent_alone() {
    let activation = Activation::enter().expect("boot Chez");
    let mut sandbox = Sandbox::new(&activation, &whitelist(), &[]).expect("build the sandbox");
    let wound = run(
        &mut sandbox,
        &activation,
        r#"(dynamic-wind (lambda () (display "in"))
                         (lambda () (let loop ([i 0]) (if (< i 1000000) (loop (+ i 1)) i)))
                         (lambda () (display "out")))"#,
    );
    let kept = run(
        &mut sandbox,
        &activation,
        "(define k #f) (+ 1 (call/cc (lambda (c) (set! k c) 1)))",
    );
    let called = run(&mut sandbox, &activation, "(k 10)");
    let next = run(&mut sandbox, &activation, "(+ 1 2)");
    assert_eq!(
        (wound, kept, called, next),
        (
            CellReport {
                outcome: CellOutcome::Value("1000000".to_owned()),
                output: "inout".to_owned(),
                error_output: String::new(),
            },
            value("2"),
            value("11"),
            value("3"),
        )
    );
}
