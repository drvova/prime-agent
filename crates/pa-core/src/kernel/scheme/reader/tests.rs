//! The reader against what Steel's own reader (`Parser::new_flat`, which
//! builds lists without lowering them) read in the same text, recorded in
//! `steels_reads.jsonl` while Steel was still built: the same datums, with
//! the same spans, or the same error at the same place. Steel's reader is the
//! dialect's, so the record is fixed: a change to it is a change to the
//! language cells speak.

use std::fmt::Write;

use super::datum::{Datum, DatumKind, Span};
use super::read;

/// A datum as text, each atom and list with its span. An abbreviation, and
/// the doc form Steel's parser wraps a documented form in, have no text of
/// their own: they are written without spans.
fn ours(datum: &Datum, out: &mut String) {
    let Span { start, end } = datum.span;
    let items = |items: &[Datum], out: &mut String| {
        for (at, item) in items.iter().enumerate() {
            if at > 0 {
                out.push(' ');
            }
            ours(item, out);
        }
    };
    match &datum.kind {
        DatumKind::List {
            items: list, tail, ..
        } if list.first().and_then(Datum::symbol) == Some("@doc") => {
            let _ = write!(out, "(@doc {}", list[1]);
            for item in &list[2..] {
                match item.symbol() {
                    Some(name) if list.len() == 4 => {
                        let _ = write!(out, " {name}");
                    }
                    _ => {
                        out.push(' ');
                        ours(item, out);
                    }
                }
            }
            assert!(tail.is_none());
            out.push(')');
        }
        DatumKind::List {
            items: list, tail, ..
        } => {
            out.push('(');
            items(list, out);
            if let Some(tail) = tail {
                out.push_str(" . ");
                ours(tail, out);
            }
            let _ = write!(out, ")@{start}..{end}");
        }
        DatumKind::Vector(list) => {
            out.push_str("#(");
            items(list, out);
            let _ = write!(out, ")@{start}..{end}");
        }
        DatumKind::Bytevector(list) => {
            out.push_str("#u8(");
            items(list, out);
            let _ = write!(out, ")@{start}..{end}");
        }
        DatumKind::Prefixed { prefix, datum } => {
            let _ = write!(out, "({} ", prefix.form());
            ours(datum, out);
            out.push(')');
        }
        DatumKind::Symbol(name) => {
            let _ = write!(out, "{name}@{start}..{end}");
        }
        DatumKind::Syntax(word) => {
            let _ = write!(out, "<{}>@{start}..{end}", word.name());
        }
        DatumKind::Keyword(_)
        | DatumKind::String(_)
        | DatumKind::Character(_)
        | DatumKind::Boolean(_)
        | DatumKind::Number(_) => {
            let _ = write!(out, "{datum}@{start}..{end}");
        }
    }
}

/// What the reader makes of `source`, written as the record writes it: its
/// datums, or its error.
fn read_text(source: &str) -> String {
    let mut text = String::new();
    match read(source) {
        Ok(datums) => {
            for datum in &datums {
                ours(datum, &mut text);
                text.push('\n');
            }
        }
        Err(error) => {
            let _ = write!(
                text,
                "error: {error} @{}..{}",
                error.span.start, error.span.end
            );
        }
    }
    text
}

/// One source and what Steel's reader read in it.
#[derive(Debug, PartialEq, serde::Deserialize)]
struct Recorded {
    source: String,
    read: String,
}

/// Every token class and structure Steel's reader takes, the quirks it
/// reads a source with, and the errors it raises, as Steel's reader read
/// them.
#[test]
fn the_reader_reads_what_steels_reader_read() {
    let recorded: Vec<Recorded> = include_str!("steels_reads.jsonl")
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    let ours: Vec<Recorded> = recorded
        .iter()
        .map(|recorded| Recorded {
            source: recorded.source.clone(),
            read: read_text(&recorded.source),
        })
        .collect();
    assert_eq!(ours, recorded);
}

/// Nesting runs on the reader's own stack, reading and dropping alike:
/// deeper than a test thread's stack holds were either to recurse.
#[test]
fn nesting_does_not_run_off_the_stack() {
    let levels = 200_000;
    let lists = format!("{}x{}", "(".repeat(levels), ")".repeat(levels));
    let quotes = format!("{}x", "'".repeat(levels));
    let counts: Vec<usize> = [lists, quotes]
        .iter()
        .map(|source| read(source).map(|datums| datums.len()).unwrap())
        .collect();
    assert_eq!(counts, vec![1, 1]);
}

#[test]
fn a_span_gives_its_line_and_column() {
    let source = "(a\n  λb\n c)";
    let spans: Vec<(usize, usize)> = [0, 5, 10]
        .into_iter()
        .map(|start| Span::new(start, start + 1).line_column(source))
        .collect();
    assert_eq!(spans, vec![(1, 1), (2, 3), (3, 2)]);
}
