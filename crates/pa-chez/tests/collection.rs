//! The collection policy keeps a large live set out of the young generations: once they are
//! large, it leaves them in one collection and goes on to the oldest generation, so later
//! collections of the young and old generations (every session's pauses) no longer trace it.

mod support;

use pa_chez::{Activation, Sandbox};
use support::{run, value, BASE};

#[test]
fn a_large_live_set_is_moved_to_the_oldest_generation() {
    let activation = Activation::enter().expect("boot Chez");
    let mut names = BASE.to_vec();
    names.extend([
        "bytes-allocated",
        "collect-maximum-generation",
        "vector-length",
    ]);
    let mut sandbox = Sandbox::new(&activation, &names, &[]).expect("build the sandbox");
    // Two million entries of four pairs each: 128 MB kept live.
    let kept = run(
        &mut sandbox,
        &activation,
        "(define (build n acc) (if (= n 0) acc (build (- n 1) (cons (list n n n) acc))))
         (define kept (build 2000000 '()))
         (car (car kept))",
    );
    // About 200 MB of short-lived vectors: several more collections trip.
    let churned = run(
        &mut sandbox,
        &activation,
        "(let loop ([i 0] [last #f])
           (if (= i 200000) (vector-length last) (loop (+ i 1) (make-vector 120 i))))",
    );
    let old = run(
        &mut sandbox,
        &activation,
        "(and (> (bytes-allocated (collect-maximum-generation)) 120000000) (car (car kept)))",
    );
    assert_eq!((kept, churned, old), (value("1"), value("120"), value("1")));
}
