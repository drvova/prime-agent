//! The harness over the committed corpus, and its builtin census.

use std::collections::HashSet;

use serde::{Deserialize, Serialize};

use super::{canonical, run_accepting, usage, Accepted, CellRun, Sequence};

/// The share of the corpus's cells Chez must match (an accepted divergence
/// counting when Chez gives its pinned result): the cells matched when it
/// was last raised, over the corpus's cells. A ratchet: each step of the
/// compatibility runtime (Phase 2) raised it to what it reached; with the
/// kernel's own functions on Chez (Phase 3) it is every cell (1032 of
/// 1032).
const CHEZ_MATCH_RATE_FLOOR: f64 = 1.0;

/// Set to `1` to write Steel's results on the corpus as the new pinned
/// snapshot instead of comparing them with it.
const BLESS_ENV: &str = "PA_KERNEL_DIFF_BLESS";

/// The corpus: cell sequences from the kernel's tests, the reference and
/// prompt examples, a normal and an error case for each builtin the
/// reference documents, and the known divergences between the engines.
const SEQUENCES: &str = include_str!("corpus/sequences.jsonl");

/// The cells on which the kernel on Chez is meant to differ from Steel, each
/// with its reason and the result Chez must give instead.
const ACCEPTED: &str = include_str!("corpus/accepted.jsonl");

/// Where Steel's pinned results on the corpus are, one cell per line.
fn snapshot_path() -> std::path::PathBuf {
    std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("src/kernel/scheme/diff/corpus/steel.jsonl")
}

/// One cell's pinned Steel result.
#[derive(Debug, PartialEq, Serialize, Deserialize)]
struct Pinned {
    sequence: String,
    index: usize,
    steel: CellRun,
}

/// Steel's results on the corpus are the ones pinned with it, so the corpus
/// also pins Steel's behavior; Chez's match rate is reported, and gated by
/// [`CHEZ_MATCH_RATE_FLOOR`].
#[test]
fn the_corpus_pins_steels_results_and_measures_chez_against_them() {
    let sequences: Vec<Sequence> = SEQUENCES
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    let accepted: Vec<Accepted> = ACCEPTED
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    let report = run_accepting(&sequences, &accepted).unwrap();
    let steel: Vec<Pinned> = report
        .per_cell
        .iter()
        .map(|cell| Pinned {
            sequence: cell.sequence.clone(),
            index: cell.index,
            steel: cell.steel.clone(),
        })
        .collect();
    if std::env::var(BLESS_ENV).is_ok_and(|bless| bless == "1") {
        let lines: Vec<String> = steel
            .iter()
            .map(|pinned| serde_json::to_string(pinned).unwrap())
            .collect();
        std::fs::write(snapshot_path(), lines.join("\n") + "\n").unwrap();
    }
    let pinned: Vec<Pinned> = std::fs::read_to_string(snapshot_path())
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    eprintln!("{}", report.summary(20));
    assert!(
        steel == pinned,
        "Steel's results on the corpus changed; if that is intended, run the test again with \
         {BLESS_ENV}=1 and review the snapshot's diff"
    );
    assert!(
        report.match_rate() >= CHEZ_MATCH_RATE_FLOOR,
        "Chez matched {:.3} of the corpus, under the floor of {CHEZ_MATCH_RATE_FLOOR}",
        report.match_rate()
    );
}

/// A builtin is counted where code calls it: not in quoted data, not under
/// a name the session defined itself.
#[test]
fn builtins_are_counted_in_call_position_unless_the_session_defined_them() {
    let mut defined = HashSet::new();
    let first = usage::builtins_called(
        "(define (first x) x) (map car '((list 1))) (length (reverse l))",
        &mut defined,
    );
    let second = usage::builtins_called("(first (car (list 1)))", &mut defined);
    assert_eq!(
        (first, second),
        (
            vec![
                "length".to_string(),
                "map".to_string(),
                "reverse".to_string()
            ],
            vec!["car".to_string(), "list".to_string()]
        )
    );
}

/// Printed hashes compare whatever order Steel's engine iterated them in,
/// written or displayed, nested or not.
#[test]
fn printed_hashes_have_their_entries_in_one_order() {
    let written =
        "(#<hashmap {\n    'b: #<hashmap {\n        'y: \"}>,\",\n        'x: 1,\n    }>,\n    'a: '(1 2),\n}> 3)";
    let displayed = "#hash((b . 2) (a . #hash((d . 4) (c . 3))))\n";
    assert_eq!(
        (canonical::canonical(written), canonical::canonical(displayed)),
        (
            "(#<hashmap {\n    'a: '(1 2),\n    'b: #<hashmap {\n        'x: 1,\n        'y: \"}>,\",\n    }>,\n}> 3)"
                .to_string(),
            "#hash((a . #hash((c . 3) (d . 4))) (b . 2))\n".to_string()
        )
    );
}
