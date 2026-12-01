//! Printed hashes with their entries in one order.
//!
//! The dialect leaves the order a hash's entries print in unspecified:
//! Steel's changed from one engine to the next (each hashed with its own
//! random state), so the same cell printed `#<hashmap {'a: 1, 'b: 2}>` in one
//! session and with `'b` first in another, and the recorded corpus was made
//! from such prints. Neither the replay's comparison nor the record relies
//! on that order: both see a cell's texts with every printed hash's entries
//! sorted. Both of the dialect's forms are sorted: the written
//! `#<hashmap {\n    key: value,\n}>` (one entry per line) and the
//! displayed `#hash((key . value) ...)`. An entry nested in another is
//! sorted within it.

/// `text` with the entries of every printed hash in it sorted.
pub(super) fn canonical(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    loop {
        let written = rest.find(WRITTEN_OPEN).map(|at| (at, Form::Written));
        let displayed = rest.find(DISPLAYED_OPEN).map(|at| (at, Form::Displayed));
        let next = match (written, displayed) {
            (Some(written), Some(displayed)) => Some(written.min(displayed)),
            (found, None) | (None, found) => found,
        };
        let Some((at, form)) = next else {
            out.push_str(rest);
            return out;
        };
        out.push_str(&rest[..at]);
        let block = &rest[at..];
        // A text that is not a whole hash (cut off, or a string that only
        // looks like one) is left as it is.
        let (text, length) =
            sorted(block, form).unwrap_or_else(|| (form.open().to_string(), form.open().len()));
        out.push_str(&text);
        rest = &block[length..];
    }
}

const WRITTEN_OPEN: &str = "#<hashmap {";
const DISPLAYED_OPEN: &str = "#hash(";

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Form {
    /// `#<hashmap {` ... `}>`, entries ended by `,` at the top level.
    Written,
    /// `#hash(` ... `)`, entries the top-level lists.
    Displayed,
}

impl Form {
    fn open(self) -> &'static str {
        match self {
            Form::Written => WRITTEN_OPEN,
            Form::Displayed => DISPLAYED_OPEN,
        }
    }
}

/// The hash at the start of `block` with its entries sorted, and the length
/// of its text in `block`; `None` when its brackets do not close.
fn sorted(block: &str, form: Form) -> Option<(String, usize)> {
    let open = form.open();
    let body_start = open.len();
    let mut depth = 0usize;
    let mut in_string = false;
    let mut escaped = false;
    // Where each top-level entry starts and ends in `block`.
    let mut entries: Vec<(usize, usize)> = Vec::new();
    let mut entry_start = body_start;
    for (offset, character) in block[body_start..].char_indices() {
        let at = body_start + offset;
        if in_string {
            match (escaped, character) {
                (true, _) => escaped = false,
                (false, '\\') => escaped = true,
                (false, '"') => in_string = false,
                (false, _) => {}
            }
            continue;
        }
        match character {
            '"' => in_string = true,
            '(' | '[' | '{' => depth += 1,
            ')' | ']' | '}' if depth > 0 => {
                depth -= 1;
                if form == Form::Displayed && depth == 0 && character == ')' {
                    entries.push((entry_start, at + 1));
                    entry_start = at + 1;
                }
            }
            '}' if form == Form::Written && block[at..].starts_with("}>") => {
                let end = at + 2;
                return Some((rebuild(block, form, &entries, at, end), end));
            }
            ')' if form == Form::Displayed => {
                let end = at + 1;
                return Some((rebuild(block, form, &entries, at, end), end));
            }
            ',' if form == Form::Written && depth == 0 => {
                entries.push((entry_start, at + 1));
                entry_start = at + 1;
            }
            _ => {}
        }
    }
    None
}

/// The hash's text with its entries (each made canonical itself) sorted,
/// the rest kept: `close..end` is its closing text, preceded by whatever
/// followed the last entry. A written entry keeps the line break and
/// indentation before it (every entry has the same); displayed entries are
/// separated by one space.
fn rebuild(
    block: &str,
    form: Form,
    entries: &[(usize, usize)],
    close: usize,
    end: usize,
) -> String {
    let open = form.open();
    let mut sorted: Vec<String> = entries
        .iter()
        .map(|&(start, stop)| canonical(&block[start..stop]))
        .collect();
    sorted.sort_by(|a, b| a.trim().cmp(b.trim()));
    let after = entries.last().map_or(open.len(), |&(_, stop)| stop);
    let mut text = open.to_string();
    match form {
        Form::Written => text.extend(sorted),
        Form::Displayed => {
            let trimmed: Vec<&str> = sorted.iter().map(|entry| entry.trim()).collect();
            text.push_str(&trimmed.join(" "));
        }
    }
    text.push_str(&block[after..close]);
    text.push_str(&block[close..end]);
    text
}
