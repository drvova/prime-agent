//! Boot is lazy, once per process, and safe to race: threads that boot at the same moment all
//! get the one instance, and each can then run Scheme.

mod support;

use std::sync::{Arc, Barrier};
use std::thread;

use pa_chez::{Activation, Sandbox};
use support::{run, value, BASE};

#[test]
fn concurrent_boots_share_one_instance() {
    const THREADS: usize = 8;
    let start = Arc::new(Barrier::new(THREADS));
    let workers: Vec<_> = (0..THREADS)
        .map(|i| {
            let start = Arc::clone(&start);
            thread::spawn(move || {
                start.wait();
                let booted = pa_chez::boot();
                let activation = Activation::enter().expect("boot Chez");
                let mut sandbox = Sandbox::new(&activation, BASE, &[]).expect("build the sandbox");
                (
                    booted,
                    run(&mut sandbox, &activation, &format!("(* {i} 2)")),
                )
            })
        })
        .collect();
    let results: Vec<_> = workers
        .into_iter()
        .map(|worker| worker.join().expect("the worker thread finished"))
        .collect();

    let expected: Vec<_> = (0..THREADS)
        .map(|i| (Ok(()), value(&(i * 2).to_string())))
        .collect();
    assert_eq!(results, expected);
}
