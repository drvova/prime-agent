//! Real cells for the kernel's differential harness: every `eval` cell of
//! saved sessions, in order per session, run on Steel and on Chez by
//! pa-core's `kernel::scheme::diff`.
//!
//! A session is read from a JSONL session file, a directory of them (walked
//! recursively), or an agent database (`agent.db`, read from a private copy
//! so the user's database is never opened, migrated or locked). A JSONL file
//! is read as it is: one the database has imported may be behind it, so the
//! current transcripts are the database's. Each session's Scheme cells are
//! one [`Sequence`]: the kernel kept their definitions from one to the next.
//! Cells of the Python kernel's tool (`python_repl`) are skipped. The cells
//! are user content: they reach only the harness and the report the caller
//! prints or writes where it was told.

use std::path::{Path, PathBuf};

use anyhow::Context as _;
use pa_core::kernel::scheme::diff::Sequence;
use pa_types::ai::{kernel_tool_language, KernelLanguage};

/// The Scheme cells of one session's JSONL text, in the order the session
/// recorded them; `name` names the sequence. Lines that are not messages,
/// or not JSON, are passed over.
#[must_use]
pub fn session_cells(name: &str, jsonl: &str) -> Sequence {
    let cells = jsonl
        .lines()
        .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
        .filter(|row| row["type"] == "message" && row["message"]["role"] == "assistant")
        .flat_map(|row| match &row["message"]["content"] {
            serde_json::Value::Array(blocks) => blocks.clone(),
            _ => Vec::new(),
        })
        .filter(|block| {
            block["type"] == "toolCall"
                && block["name"]
                    .as_str()
                    .and_then(kernel_tool_language)
                    .is_some_and(|language| language == KernelLanguage::Scheme)
        })
        .filter_map(|block| block["arguments"]["code"].as_str().map(str::to_string))
        .collect();
    Sequence {
        name: name.to_string(),
        cells,
    }
}

/// Every session under `paths` with at least one Scheme cell: each path a
/// JSONL session file, a directory of them, or an agent database (a file
/// ending in `.db`).
///
/// # Errors
/// A path cannot be read, or a database cannot be copied or opened.
pub fn collect(paths: &[PathBuf]) -> anyhow::Result<Vec<Sequence>> {
    let mut sequences = Vec::new();
    for path in paths {
        if path.is_dir() {
            let mut files = Vec::new();
            session_files(path, &mut files)?;
            files.sort();
            for file in files {
                let text = std::fs::read_to_string(&file)
                    .with_context(|| format!("reading {}", file.display()))?;
                sequences.push(session_cells(&file.display().to_string(), &text));
            }
        } else if path.extension().is_some_and(|extension| extension == "db") {
            // A private copy, with its write-ahead log, removed with the
            // directory it is in.
            let copy_dir = tempfile::tempdir()?;
            let copy = copy_dir.path().join("agent.db");
            std::fs::copy(path, &copy).with_context(|| format!("copying {}", path.display()))?;
            for suffix in ["-wal", "-shm"] {
                let mut side = path.as_os_str().to_owned();
                side.push(suffix);
                let mut target = copy.as_os_str().to_owned();
                target.push(suffix);
                if Path::new(&side).exists() {
                    std::fs::copy(&side, &target)?;
                }
            }
            let store = pa_core::session::store::open_database(&copy)?;
            let mut locators = store.held_locators()?;
            locators.sort();
            for locator in locators {
                let bytes = store.read(&locator)?;
                sequences.push(session_cells(
                    &locator.display().to_string(),
                    &String::from_utf8_lossy(&bytes),
                ));
            }
        } else {
            let text = std::fs::read_to_string(path)
                .with_context(|| format!("reading {}", path.display()))?;
            sequences.push(session_cells(&path.display().to_string(), &text));
        }
    }
    sequences.retain(|sequence| !sequence.cells.is_empty());
    Ok(sequences)
}

/// The `.jsonl` files under `dir`, recursively.
fn session_files(dir: &Path, files: &mut Vec<PathBuf>) -> anyhow::Result<()> {
    for entry in std::fs::read_dir(dir).with_context(|| format!("listing {}", dir.display()))? {
        let path = entry?.path();
        if path.is_dir() {
            session_files(&path, files)?;
        } else if path
            .extension()
            .is_some_and(|extension| extension == "jsonl")
        {
            files.push(path);
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    const FIXTURE: &str = include_str!(
        "../../pa-core/tests/fixtures/compaction_retention/synthetic-config-refactor.jsonl"
    );

    /// A session's `eval` cells come out in order; other tool calls and
    /// rows do not.
    #[test]
    fn a_sessions_eval_cells_are_extracted_in_order() {
        let mut session = format!("{FIXTURE}\n");
        session.push_str(
            r#"{"type":"message","id":"python","message":{"role":"assistant","content":[{"type":"toolCall","id":"p1","name":"python_repl","arguments":{"code":"print(1)"}}]}}"#,
        );
        session.push_str("\nnot json\n");
        let sequence = session_cells("fixture", &session);
        assert_eq!(
            (sequence.cells.len(), &sequence.cells[..5]),
            (
                13,
                &[
                    "(fs-read \"crates/config-core/src/lib.rs\")".to_string(),
                    "(fs-read \"crates/config-core/src/parse.rs\")".to_string(),
                    "(fs-write \"crates/config-core/src/raw.rs\" raw-source)".to_string(),
                    "(fs-edit \"crates/config-core/src/parse.rs\" \"fn parse(\" \"fn parse_raw(\")"
                        .to_string(),
                    "(bash \"cargo test -p config-core\")".to_string(),
                ][..]
            )
        );
    }

    /// An agent database's sessions are read from it, each under its
    /// locator, and the database itself is left as it was.
    #[test]
    fn an_agent_databases_sessions_are_read_from_a_copy() {
        let dir = tempfile::tempdir().unwrap();
        let database = dir.path().join("agent.db");
        let locator = dir.path().join("sessions").join("one.jsonl");
        {
            let store = pa_core::session::store::open_database(&database).unwrap();
            store
                .create(&locator, &mut |out| out.write_all(FIXTURE.as_bytes()))
                .unwrap();
        }
        let before = std::fs::read(&database).unwrap();
        let sequences = collect(std::slice::from_ref(&database)).unwrap();
        assert_eq!(
            (sequences, std::fs::read(&database).unwrap() == before),
            (
                vec![session_cells(&locator.display().to_string(), FIXTURE)],
                true
            )
        );
    }
}
