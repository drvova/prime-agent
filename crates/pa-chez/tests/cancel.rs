//! A cell that never ends stops promptly once its token is cancelled, and its sandbox stays
//! usable.

mod support;

use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

use pa_chez::{Activation, CancelToken, CellOutcome, CellReport, HostFunction, Sandbox};
use support::{run, value, BASE};

/// Generous bound on the stop latency (it is about 0.1 ms) for a loaded CI machine.
const STOP_BOUND: Duration = Duration::from_millis(500);

#[test]
fn an_infinite_loop_stops_when_cancelled() {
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
        let mut sandbox = Sandbox::new(&activation, BASE, &[started]).expect("build the sandbox");
        let stopped = sandbox.run_cell(
            &activation,
            r#"(display "before") (started "") (let loop () (loop))"#,
            &cell_token,
        );
        done_tx.send(Instant::now()).expect("the test is waiting");
        let next = run(&mut sandbox, &activation, "(+ 1 2)");
        (stopped, next)
    });

    started_rx.recv().expect("the cell started");
    let cancelled_at = Instant::now();
    token.cancel();
    let stopped_at = done_rx.recv().expect("the cell stopped");
    let (stopped, next) = worker.join().expect("the worker thread finished");

    assert_eq!(
        (stopped, next),
        (
            CellReport {
                outcome: CellOutcome::Cancelled,
                output: "before".to_owned(),
                error_output: String::new(),
            },
            value("3"),
        )
    );
    let latency = stopped_at.duration_since(cancelled_at);
    assert!(latency < STOP_BOUND, "stopped {latency:?} after the cancel");
}
