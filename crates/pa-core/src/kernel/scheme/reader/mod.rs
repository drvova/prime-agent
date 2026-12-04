//! The reader of the dialect cells speak: Steel's surface syntax,
//! independent of the engine that runs what it reads.
//!
//! [`read`] turns source text into datums, each with the byte span of its
//! text ([`Span::line_column`] gives its line and column), and accepts and
//! refuses exactly what Steel's own reader (`steel-parser` 0.8.3) did, with
//! the same messages (`tests.rs` holds it to what Steel's reader read, as
//! recorded in `steels_reads.jsonl`): the same tokens (lexer.rs), numbers (number.rs) and list
//! structure, datum comments, dots and doc comments (parser.rs). Where Steel
//! read oddly, it reads the same way; lexer.rs lists those quirks.
//!
//! What it does not do is Steel's lowering: turning a list headed by
//! `define`, `lambda` or `if` into a special form, and the errors that can
//! raise (`(define)`, `(if 1)`). Those belong to the front end that compiles
//! the datums. It does record which lists Steel's parser lowers
//! ([`ReadAs`]), since what reads Steel's parsed forms sees a definition
//! only there.
//!
//! The reader keeps its own stack, so no depth of nesting in the source
//! runs off the thread's, and neither does dropping what it read.

mod datum;
mod keywords;
mod lexer;
mod number;
mod parser;
#[cfg(test)]
mod tests;

use std::fmt;

pub(crate) use datum::{Datum, DatumKind, ReadAs, Span, SyntaxWord};
// Read by the Chez front end only (`kernel::scheme::chez`).
pub(crate) use datum::Prefix;
pub(crate) use keywords::{read_code, spelled};
pub(crate) use parser::read;

/// Why a source could not be read, and where.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct ReadError {
    pub(crate) kind: ReadErrorKind,
    pub(crate) span: Span,
}

/// Steel's `ParseError`s the reader can raise, with its wording.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum ReadErrorKind {
    /// A closing bracket that does not match the open one, which expected
    /// this one.
    MismatchedParen(char),
    UnexpectedEof,
    /// A closing bracket with nothing open.
    UnexpectedChar(char),
    Syntax(String),
}

impl fmt::Display for ReadError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match &self.kind {
            ReadErrorKind::MismatchedParen(close) => {
                write!(formatter, "Mismatched parenthesis, expected \"{close}\"")
            }
            ReadErrorKind::UnexpectedEof => formatter.write_str("Unexpected EOF"),
            ReadErrorKind::UnexpectedChar(letter) => {
                write!(formatter, "Unexpected character: {letter:?}")
            }
            ReadErrorKind::Syntax(message) => write!(formatter, "Syntax Error: {message}"),
        }
    }
}

impl std::error::Error for ReadError {}
