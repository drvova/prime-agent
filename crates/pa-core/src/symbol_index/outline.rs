//! A file's outline: its definitions, each with the lines it spans, read by
//! the index's own line patterns (`fs-read`'s `outline: #t`).
//!
//! A definition runs from its line to the last line before the next
//! non-blank line indented no deeper than it, plus that line when it only
//! closes what the definition opened (`}`, `);`, `end`). Nested definitions
//! (a method in an `impl` or a class) lie inside their parent's span.

use std::path::Path;

use super::{parse, Language};

/// One definition of an outline: what introduces it and the 1-based lines
/// it spans.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Outlined {
    pub(crate) name: String,
    pub(crate) kind: String,
    pub(crate) start: usize,
    pub(crate) end: usize,
}

/// The width of a line's leading whitespace (a tab counts as four).
fn indent(line: &str) -> usize {
    line.chars()
        .take_while(|letter| letter.is_whitespace())
        .map(|letter| if letter == '\t' { 4 } else { 1 })
        .sum()
}

/// Whether `line` only closes a block.
fn closes(line: &str) -> bool {
    let trimmed = line.trim();
    trimmed == "end"
        || (!trimmed.is_empty()
            && trimmed
                .chars()
                .all(|letter| matches!(letter, '}' | ')' | ']' | ';' | ',')))
}

/// The outline of `text`, read as `path`'s language; `None` for a file the
/// index reads no definitions in (its extension names no language it knows).
pub(crate) fn outline(path: &Path, text: &str) -> Option<Vec<Outlined>> {
    let language = Language::of(path)?;
    let lines: Vec<&str> = text.lines().collect();
    let (definitions, _identifiers) = parse(language, text);
    Some(
        definitions
            .into_iter()
            .map(|definition| {
                let start = definition.line as usize;
                let depth = indent(lines[start - 1]);
                let mut end = lines.len();
                for (at, line) in lines.iter().enumerate().skip(start) {
                    if line.trim().is_empty() || indent(line) > depth {
                        continue;
                    }
                    end = if closes(line) { at + 1 } else { at };
                    break;
                }
                // Trailing blank lines are not part of it.
                while end > start && lines[end - 1].trim().is_empty() {
                    end -= 1;
                }
                Outlined {
                    name: definition.name,
                    kind: definition.kind,
                    start,
                    end,
                }
            })
            .collect(),
    )
}
