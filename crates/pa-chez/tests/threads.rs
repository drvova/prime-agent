//! Sandboxes on different threads run at the same time and see only their own definitions.

mod support;

use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::Duration;

use pa_chez::{Activation, HostFunction, Sandbox};
use support::{run, value, BASE};

/// How long a cell waits for the other thread's cell to arrive before failing.
const MEET_TIMEOUT: Duration = Duration::from_secs(60);

/// A host function that returns only once `parties` cells have called it: proof that the
/// cells ran at the same time. Fails after `MEET_TIMEOUT`.
fn meeting_point(parties: usize) -> HostFunction {
    let arrived = Arc::new((Mutex::new(0_usize), Condvar::new()));
    HostFunction::new("meet", move |_| {
        let (count, all_here) = &*arrived;
        let mut count = count.lock().expect("lock the arrival count");
        *count += 1;
        all_here.notify_all();
        let (count, timeout) = all_here
            .wait_timeout_while(count, MEET_TIMEOUT, |count| *count < parties)
            .expect("wait for the other cell");
        if timeout.timed_out() {
            Err(format!("only {} of {parties} cells arrived", *count))
        } else {
            Ok("met".to_owned())
        }
    })
}

#[test]
fn two_sandboxes_run_concurrently_and_stay_isolated() {
    let meet = meeting_point(2);
    let workers: Vec<_> = [("a", "b"), ("b", "a")]
        .into_iter()
        .map(|(name, other)| {
            let meet = meet.clone();
            thread::spawn(move || {
                let activation = Activation::enter().expect("boot Chez");
                let mut sandbox =
                    Sandbox::new(&activation, BASE, &[meet]).expect("build the sandbox");
                run(
                    &mut sandbox,
                    &activation,
                    &format!(r#"(define who "{name}") (define only-{name} #t)"#),
                );
                // Both cells allocate while the other runs, so the collections they trip need
                // both threads at the rendezvous.
                let report = run(
                    &mut sandbox,
                    &activation,
                    r#"(meet "")
                       (let loop ([i 0] [j 0] [keep '()])
                         (cond
                           [(= i 300000) who]
                           [(= j 1000) (loop (+ i 1) 0 '())]
                           [else (loop (+ i 1) (+ j 1) (cons (make-vector 10 i) keep))]))"#,
                );
                // The other sandbox defined its name before either cell passed `meet`.
                let others = run(
                    &mut sandbox,
                    &activation,
                    &format!("(guard (c [#t 'unbound]) only-{other})"),
                );
                (report, others)
            })
        })
        .collect();
    let results: Vec<_> = workers
        .into_iter()
        .map(|worker| worker.join().expect("the worker thread finished"))
        .collect();

    assert_eq!(
        results,
        vec![
            (value(r#""a""#), value("unbound")),
            (value(r#""b""#), value("unbound")),
        ]
    );
}
