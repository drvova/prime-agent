//! A host function that blocks does not stall the rest of the process: its thread is
//! deactivated for the call, so another thread's cell keeps allocating and collecting.

mod support;

use std::sync::{mpsc, Mutex};
use std::thread;
use std::time::Duration;

use pa_chez::{Activation, HostFunction, Sandbox};
use support::{run, value, BASE};

/// How long the test waits for the allocating cell before calling the process stalled.
const STALL_TIMEOUT: Duration = Duration::from_secs(60);

#[test]
fn a_blocked_host_call_does_not_stall_another_threads_collections() {
    let (entered_tx, entered_rx) = mpsc::channel();
    let (release_tx, release_rx) = mpsc::channel::<()>();
    let release_rx = Mutex::new(release_rx);
    let block = HostFunction::new("block", move |_| {
        entered_tx.send(()).expect("the test is waiting");
        release_rx
            .lock()
            .expect("lock the release channel")
            .recv()
            .expect("the test releases the call");
        Ok("released".to_owned())
    });
    let blocked = thread::spawn(move || {
        let activation = Activation::enter().expect("boot Chez");
        let mut sandbox = Sandbox::new(&activation, BASE, &[block]).expect("build the sandbox");
        run(&mut sandbox, &activation, r#"(block "")"#)
    });
    entered_rx.recv().expect("the host call started");

    let (allocated_tx, allocated_rx) = mpsc::channel();
    let allocating = thread::spawn(move || {
        let activation = Activation::enter().expect("boot Chez");
        let mut names = BASE.to_vec();
        names.push("collections");
        let mut sandbox = Sandbox::new(&activation, &names, &[]).expect("build the sandbox");
        // About 400 MB allocated in short-lived vectors: dozens of collections, each of which
        // needs every active thread at the rendezvous.
        let report = run(
            &mut sandbox,
            &activation,
            "(let ([before (collections)] [last #f])
                 (let loop ([i 0])
                   (when (< i 400000) (set! last (make-vector 120 i)) (loop (+ i 1))))
                 (> (collections) (+ before 10)))",
        );
        allocated_tx.send(report).expect("the test is waiting");
    });

    let allocated = allocated_rx.recv_timeout(STALL_TIMEOUT);
    release_tx.send(()).expect("the blocked call is waiting");
    let unblocked = blocked.join().expect("the blocked thread finished");
    allocating.join().expect("the allocating thread finished");

    assert_eq!(
        (allocated, unblocked),
        (Ok(value("#t")), value(r#""released""#))
    );
}
