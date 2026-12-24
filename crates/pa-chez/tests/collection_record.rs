//! The collection policy's record of the oldest generation's live data stays current when a
//! collection the runtime did not make (here a sandbox given `collect`) collects the oldest
//! generation. The record bounds the old generation: with a stale one, data that dies there
//! piles up to the live set the oldest generation held before.

mod support;

use pa_chez::{Activation, Sandbox};
use support::{run, value, BASE};

/// The most the old generation may hold while 64 MB lists are tenured and die there, once the
/// oldest generation holds next to nothing: the old generation is collected past the policy's
/// 64 MB floor, plus what one trip tenures. A record still at the dropped live set (about
/// 380 MB) lets it reach about 340 MB.
const OLD_MOST_MB: u64 = 250;

#[test]
fn a_full_collection_the_runtime_did_not_make_is_recorded() {
    let activation = Activation::enter().expect("boot Chez");
    let mut names = BASE.to_vec();
    names.extend([
        "collect",
        "collect-maximum-generation",
        "bytes-allocated",
        "max",
        "quotient",
    ]);
    let mut sandbox = Sandbox::new(&activation, &names, &[]).expect("build the sandbox");
    // About 380 MB kept live: the policy's own full collection records a large live set.
    let kept = run(
        &mut sandbox,
        &activation,
        "(define (build n acc) (if (= n 0) acc (build (- n 1) (cons (list n n n) acc))))
         (define kept (build 6000000 '()))
         (length kept)",
    );
    // The live set is dropped and reclaimed by a full collection the policy did not make.
    let dropped = run(
        &mut sandbox,
        &activation,
        "(set! kept #f)
         (collect (collect-maximum-generation))
         (< (bytes-allocated (collect-maximum-generation)) 64000000)",
    );
    // Lists of 64 MB, each live until the next replaces it: they are tenured and then die in
    // the old generation.
    let old_most = run(
        &mut sandbox,
        &activation,
        &format!(
            "(define recent '())
             (let loop ([i 0] [most 0])
               (if (= i 16)
                   (< (quotient most 1048576) {OLD_MOST_MB})
                   (begin
                     (set! recent (build 1000000 '()))
                     (loop (+ i 1)
                           (max most (bytes-allocated (- (collect-maximum-generation) 1)))))))"
        ),
    );
    assert_eq!(
        (kept, dropped, old_most),
        (value("6000000"), value("#t"), value("#t"))
    );
}
