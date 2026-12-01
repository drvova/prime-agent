//! The soft heap cap stops a runaway allocation recoverably: the cell ends with
//! `HeapCapExceeded`, its garbage is collected, and the next cell runs.

mod support;

use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc};
use std::thread;

use pa_chez::{set_heap_cap, Activation, CellOutcome, HeapCap, Sandbox};
use support::{run, value, BASE};

const MIB: u64 = 1024 * 1024;

/// Set in the child process's environment; the child test does nothing without it.
const CHILD_ENV: &str = "PA_CHEZ_HEAP_CAP_CHILD";

/// What the child prints once every assertion held.
const CHILD_DONE: &str = "heap cap child: every cell ended as expected";

/// A cell that runs well past one timer slice without allocating, so a standing cap verdict
/// stops it.
const LONG: &str = "(let loop ([i 0]) (if (= i 100000) i (loop (+ i 1))))";

/// A sandbox whose cells can collect and measure the heap.
fn measuring_sandbox(activation: &Activation) -> Sandbox {
    let mut names = BASE.to_vec();
    names.extend(["collect", "collect-maximum-generation", "bytes-allocated"]);
    Sandbox::new(activation, &names, &[]).expect("build the sandbox")
}

/// The bytes the heap holds after a full collection. Call it while no other thread is
/// active: the cell collects.
fn live_bytes(sandbox: &mut Sandbox, activation: &Activation) -> u64 {
    match run(
        sandbox,
        activation,
        "(collect (collect-maximum-generation)) (bytes-allocated)",
    )
    .outcome
    {
        CellOutcome::Value(bytes) => bytes.parse::<u64>().expect("a byte count"),
        other => panic!("the measuring cell failed: {other:?}"),
    }
}

#[test]
fn the_heap_cap_stops_a_runaway_cell_and_the_next_cell_runs() {
    let activation = Activation::enter().expect("boot Chez");
    let mut sandbox = measuring_sandbox(&activation);
    set_heap_cap(HeapCap::Bytes(
        live_bytes(&mut sandbox, &activation) + 128 * MIB,
    ));

    let runaway = run(
        &mut sandbox,
        &activation,
        "(let loop ([l '()]) (loop (cons (make-vector 100 0) l)))",
    );
    let next = run(&mut sandbox, &activation, "(length (list 1 2 3))");
    set_heap_cap(HeapCap::Unlimited);

    assert!(
        matches!(runaway.outcome, CellOutcome::HeapCapExceeded(_)),
        "the runaway cell ended with {runaway:?}"
    );
    assert_eq!(next, value("3"));
}

/// Two threads run cells at once while the heap's live data stays over the cap, so each of
/// their cells is stopped by the cap's verdict and asks for the full collection that renews
/// it while the other thread is active. Chez refuses `collect` while two threads are active
/// anywhere but the collect-request handler, and that refusal ends the process.
#[test]
fn heap_cap_with_two_active_threads_child() {
    if std::env::var_os(CHILD_ENV).is_none() {
        return;
    }
    let activation = Activation::enter().expect("boot Chez");
    let mut sandbox = measuring_sandbox(&activation);
    let baseline = live_bytes(&mut sandbox, &activation);
    // 64 MiB kept live, then a cap 32 MiB above the baseline: the verdict stands.
    run(
        &mut sandbox,
        &activation,
        "(define kept (let loop ([i 0] [l '()])
                        (if (= i 512) l (loop (+ i 1) (cons (make-vector 16384 0) l)))))",
    );
    set_heap_cap(HeapCap::Bytes(baseline + 32 * MIB));
    // About 64 MiB of garbage trips the collection that reaches the verdict.
    let tripping = run(
        &mut sandbox,
        &activation,
        "(let loop ([i 0]) (when (< i 1000000) (make-vector 6 i) (loop (+ i 1))))",
    );
    // Inactive while the other thread starts: it collects alone at first.
    drop(activation);

    let stop = Arc::new(AtomicBool::new(false));
    let (ran, first_ran) = mpsc::channel();
    let other = thread::spawn({
        let stop = Arc::clone(&stop);
        move || {
            // One activation across every cell: the thread stays active between them.
            let activation = Activation::enter().expect("activate the other thread");
            let mut sandbox = Sandbox::new(&activation, BASE, &[]).expect("build the sandbox");
            let mut outcomes = Vec::new();
            while !stop.load(Ordering::SeqCst) {
                outcomes.push(run(&mut sandbox, &activation, LONG).outcome);
                // The main thread stops listening after the first cell; later sends fail.
                ran.send(()).ok();
            }
            outcomes
        }
    });
    first_ran.recv().expect("the other thread ran a cell");

    let activation = Activation::enter().expect("activate the main thread again");
    let stopped: Vec<CellOutcome> = (0..10)
        .map(|_| run(&mut sandbox, &activation, LONG).outcome)
        .collect();
    let released = run(&mut sandbox, &activation, "(set! kept #f) (null? kept)");
    // Stopped by the verdict, if it still stands; its full collection then lifts it.
    run(&mut sandbox, &activation, LONG);
    let next = run(&mut sandbox, &activation, LONG);
    // Inactive while the other thread finishes: its last collection needs no partner.
    drop(activation);
    stop.store(true, Ordering::SeqCst);
    let others = other.join().expect("the other thread finished");
    set_heap_cap(HeapCap::Unlimited);

    let capped = |outcome: &CellOutcome| matches!(outcome, CellOutcome::HeapCapExceeded(_));
    assert!(capped(&tripping.outcome), "the tripping cell: {tripping:?}");
    assert!(
        stopped.iter().all(capped),
        "the main thread's cells: {stopped:?}"
    );
    assert!(
        others.iter().any(capped),
        "the other thread's cells: {others:?}"
    );
    // A cell of the other thread that ran once the verdict was lifted finishes.
    let finished = CellOutcome::Value("100000".to_owned());
    assert!(
        others
            .iter()
            .all(|outcome| capped(outcome) || *outcome == finished),
        "the other thread's cells: {others:?}"
    );
    assert_eq!((released, next), (value("#f"), value("100000")));
    eprintln!("{CHILD_DONE}");
}

/// Runs the child in its own process: a refused collection would end the process it runs in.
#[test]
fn the_heap_cap_stops_cells_on_two_active_threads() {
    let output = Command::new(std::env::current_exe().expect("the test binary"))
        .args([
            "--exact",
            "heap_cap_with_two_active_threads_child",
            "--nocapture",
            "--test-threads=1",
        ])
        .env(CHILD_ENV, "1")
        .output()
        .expect("run the child process");
    let stderr = String::from_utf8_lossy(&output.stderr);

    assert!(output.status.success(), "the child failed: {stderr}");
    assert!(
        stderr.contains(CHILD_DONE),
        "the child did not finish: {stderr}"
    );
}
