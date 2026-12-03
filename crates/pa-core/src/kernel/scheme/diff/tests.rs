//! The replay of the committed corpus, and its builtin census.

use std::collections::{HashMap, HashSet};
use std::fmt::Write as _;

use serde::{Deserialize, Serialize};

use super::{canonical, replay, usage, Accepted, CellRun, Outcome, Sequence, CPU_SATURATION_LOCK};

/// The share of the corpus's cells the kernel must match (an accepted
/// divergence counting when the kernel gives its pinned result): every cell
/// (1036 of 1036). A ratchet: it rose with each step of the move to Chez,
/// and stays at every cell now that Chez is the kernel's only engine.
const MATCH_RATE_FLOOR: f64 = 1.0;

/// Set to `1` to write the kernel's results on the corpus as the new
/// record, keeping Steel's for the accepted divergences, instead of
/// comparing them with it.
const BLESS_ENV: &str = "PA_KERNEL_DIFF_BLESS";

/// The corpus: cell sequences from the kernel's tests, the reference and
/// prompt examples, a normal and an error case for each builtin the
/// reference documents, and the known divergences from Steel.
const SEQUENCES: &str = include_str!("corpus/sequences.jsonl");

/// The cells on which the kernel is meant to differ from Steel's recorded
/// results, each with its reason and the result the kernel must give
/// instead.
const ACCEPTED: &str = include_str!("corpus/accepted.jsonl");

/// How many changed cells a failure lists, and how many characters of each
/// changed field it shows.
const CHANGES_SHOWN: usize = 20;
const FIELD_CHARS_SHOWN: usize = 300;

/// Where the record of the corpus's results is, one cell per line.
fn record_path() -> std::path::PathBuf {
    std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("src/kernel/scheme/diff/corpus/expected.jsonl")
}

/// One cell's recorded result: Steel's, or the kernel's once a bless wrote
/// it.
#[derive(Debug, PartialEq, Serialize, Deserialize)]
struct Recorded {
    sequence: String,
    index: usize,
    expected: CellRun,
}

/// `text` cut to what a failure shows of it.
fn shown(text: Option<&str>) -> String {
    match text {
        None => "none".to_string(),
        Some(text) => {
            let cut: String = text.chars().take(FIELD_CHARS_SHOWN).collect();
            match text.chars().count().saturating_sub(FIELD_CHARS_SHOWN) {
                0 => format!("{cut:?}"),
                more => format!("{cut:?} (and {more} more chars)"),
            }
        }
    }
}

/// The corpus replayed on the kernel matches its record, cell for cell, at
/// [`MATCH_RATE_FLOOR`]. With [`BLESS_ENV`] set, the record is rewritten
/// from the kernel's results first (an accepted divergence keeps Steel's
/// recorded result, which its reason is about), so a deliberate change shows
/// as the record's diff.
#[test]
fn the_kernel_gives_the_corpus_recorded_results() {
    let _saturating = CPU_SATURATION_LOCK.blocking_lock();
    let sequences: Vec<Sequence> = SEQUENCES
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    let accepted: Vec<Accepted> = ACCEPTED
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    let read = || -> Vec<Recorded> {
        std::fs::read_to_string(record_path())
            .unwrap()
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect()
    };
    let by_cell = |recorded: Vec<Recorded>| -> HashMap<(String, usize), CellRun> {
        recorded
            .into_iter()
            .map(|cell| ((cell.sequence, cell.index), cell.expected))
            .collect()
    };
    let mut report = replay(&sequences, &by_cell(read()), &accepted).unwrap();
    if std::env::var(BLESS_ENV).is_ok_and(|bless| bless == "1") {
        let lines: Vec<String> = report
            .per_cell
            .iter()
            .map(|cell| {
                let divergence = accepted.iter().any(|divergence| {
                    divergence.sequence == cell.sequence && divergence.index == cell.index
                });
                let expected = match (&cell.expected, divergence) {
                    (Some(recorded), true) => recorded.clone(),
                    (Some(_) | None, _) => cell.chez.clone(),
                };
                serde_json::to_string(&Recorded {
                    sequence: cell.sequence.clone(),
                    index: cell.index,
                    expected,
                })
                .unwrap()
            })
            .collect();
        std::fs::write(record_path(), lines.join("\n") + "\n").unwrap();
        report = replay(&sequences, &by_cell(read()), &accepted).unwrap();
    }
    eprintln!("{}", report.summary(20));
    let changed: Vec<String> = report
        .per_cell
        .iter()
        .filter(|cell| matches!(cell.outcome, Outcome::Differ(_)))
        .map(|cell| {
            let mut text = format!("{} cell {}", cell.sequence, cell.index);
            let wanted = accepted
                .iter()
                .find(|divergence| {
                    divergence.sequence == cell.sequence && divergence.index == cell.index
                })
                .map(|divergence| &divergence.chez)
                .or(cell.expected.as_ref());
            let Some(wanted) = wanted else {
                text.push_str(": not in the record");
                return text;
            };
            let got = &cell.chez;
            for (field, before, after) in [
                ("result", wanted.result.as_deref(), got.result.as_deref()),
                ("output", Some(&*wanted.output), Some(&*got.output)),
                (
                    "error_output",
                    Some(&*wanted.error_output),
                    Some(&*got.error_output),
                ),
                ("error", wanted.error.as_deref(), got.error.as_deref()),
            ] {
                if before != after {
                    let _ = write!(
                        text,
                        "\n  {field}: recorded {} got {}",
                        shown(before),
                        shown(after)
                    );
                }
            }
            text
        })
        .collect();
    assert!(
        report.match_rate() >= MATCH_RATE_FLOOR,
        "the kernel matched {:.3} of the corpus, under the floor of {MATCH_RATE_FLOOR}. If a \
         change is intended, run the test again with {BLESS_ENV}=1 and review the record's \
         diff. {} cells differ{}:\n{}",
        report.match_rate(),
        changed.len(),
        if changed.len() > CHANGES_SHOWN {
            format!(", the first {CHANGES_SHOWN} shown")
        } else {
            String::new()
        },
        changed[..changed.len().min(CHANGES_SHOWN)].join("\n")
    );
}

/// A cell that shows its working directory shows `$CWD` whether it prints it
/// or writes it as a string, which escapes its backslashes (Windows's
/// separators; here, a directory named with one).
#[cfg(unix)]
#[test]
fn the_working_directory_reads_as_cwd_printed_or_written() {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path().join("a\\b");
    std::fs::create_dir(&dir).unwrap();
    let runs = tokio::runtime::Runtime::new()
        .unwrap()
        .block_on(super::kernel::run(
            &[r#"(display (session-info "cwd")) (session-info "cwd")"#.to_string()],
            &dir,
        ))
        .unwrap();
    assert_eq!(
        runs,
        vec![CellRun {
            result: Some("\"$CWD\"".to_string()),
            output: "$CWD".to_string(),
            error_output: String::new(),
            error: None,
        }]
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

/// Printed hashes compare whatever order they were printed in, written or
/// displayed, nested or not.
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
