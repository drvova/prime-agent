//! The persistent trie behind Steel's hashes on Chez (`prelude/hash.ss`).

use pa_chez::{Activation, CancelToken, StepBudget};

use super::{ChezCell, ChezSession};

/// Every key stays found and every removed key gone, through hash
/// collisions (keys sharing all their hash bits), paths that share most of
/// their bits, and the real key hash over many keys. In the session's own
/// environment, where the prelude's reserved names are in reach.
#[test]
fn the_trie_keeps_every_key_through_collisions_deep_paths_and_removals() {
    let activation = Activation::enter().unwrap();
    let mut session = ChezSession::new(&activation).unwrap();
    let cells = [
        "(define (check-trie hash-of n)
           (define (insert i node)
             (if (< i n)
                 (insert (+ i 1) (%node-insert node (%make-hentry (hash-of i) i (* i i) i) 0))
                 node))
           (define (remove i node)
             (if (< i n)
                 (remove (+ i 3) (or (%node-remove node (hash-of i) i 0) %empty-node))
                 node))
           (define (found? node i)
             (let ([entry (%node-lookup node (hash-of i) i)])
               (if (= (modulo i 3) 0)
                   (not entry)
                   (and entry (= (%hentry-value entry) (* i i))))))
           (define (all-found? node i)
             (or (= i n) (and (found? node i) (all-found? node (+ i 1)))))
           (let ([node (remove 0 (insert 0 %empty-node))])
             (and (all-found? node 0)
                  (= (length (%node-entries node '())) (- n (quotient (+ n 2) 3))))))",
        "(list (check-trie (lambda (i) (modulo i 7)) 300)
               (check-trie (lambda (i) (bitwise-and (* i 1048576) 1073741823)) 300)
               (check-trie %key-hash 5000))",
    ];
    let runs: Vec<ChezCell> = cells
        .iter()
        .map(|cell| {
            session
                .run_as(
                    &activation,
                    cell,
                    &CancelToken::new(),
                    &StepBudget::unlimited(),
                    "%cell-run",
                    super::Dialect::Kernel,
                )
                .unwrap()
                .0
        })
        .collect();
    assert_eq!(
        runs.last()
            .map(|cell| (cell.result.clone(), cell.error.clone())),
        Some((Some("(#true #true #true)".to_string()), None))
    );
}
