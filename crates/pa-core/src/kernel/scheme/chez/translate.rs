//! Steel datums as Chez source text.
//!
//! The reader ([`super::super::reader`]) reads a cell as Steel does; this
//! writes what it read back out in Chez's syntax, so Chez's own reader reads
//! the same data: symbols (between bars when Chez would read the spelling as
//! something else), numbers, strings, characters, booleans, lists, vectors,
//! bytevectors and the quotation forms. Nothing is lowered here: a Steel
//! form Chez has no meaning for (keyword arguments in a `define`, `struct`)
//! reaches the compatibility runtime as written.
//!
//! A keyword `#:name` is the symbol whose name is `#:name`, written `|#:name|`:
//! that is the value Steel itself passes for a keyword at run time (a
//! `SymbolV` named `#:name`, which the call contracts' `%contract-check`
//! reads), so the compatibility runtime finds keyword arguments where Steel's
//! lowered `define` does. In code a keyword is quoted, `'|#:name|`, since
//! Steel evaluates it to itself; inside a quotation it is the bare symbol.

use std::fmt::Write as _;

use super::super::limits::SOURCE_DEPTH;
use super::super::reader::{Datum, DatumKind, Prefix, ReadError};

/// Why a cell has no Chez text.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Untranslatable {
    /// Steel's reader refuses the source.
    Read(ReadError),
    /// The source nests deeper than the kernel compiles
    /// ([`SOURCE_DEPTH`]).
    TooDeep,
}

/// One top-level form, as the cell protocol runs it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum TopLevel {
    /// A definition: run as written, its value never the cell's.
    Definition(String),
    /// An expression: its value may be the cell's result.
    Expression(String),
}

/// How the datum being written is read: as code, quoted data, or inside a
/// quasiquotation at a depth.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Mode {
    Code,
    Data,
    /// Inside this many quasiquotations (or quasisyntaxes): an unquote at
    /// depth 1 returns to code.
    Quasi(usize),
}

/// The heads that make a top-level form a definition: its value is never a
/// cell's result (Steel's `define` returns void).
const DEFINING_HEADS: &[&str] = &[
    "define",
    "define-syntax",
    "define-values",
    "define-record-type",
    "struct",
    "require",
];

/// Reads `source` as Steel does and writes each top-level form as Chez text.
///
/// # Errors
/// [`Untranslatable::Read`] when Steel's reader refuses the source,
/// [`Untranslatable::TooDeep`] when it nests past [`SOURCE_DEPTH`].
pub(crate) fn translate(source: &str) -> Result<Vec<TopLevel>, Untranslatable> {
    let forms = super::super::reader::read(source).map_err(Untranslatable::Read)?;
    let mut translated = Vec::with_capacity(forms.len());
    for form in &forms {
        // `;;@doc` lines wrap the form after them as `(@doc "lines" form)`:
        // the form itself is what runs.
        let form = documented(form).unwrap_or(form);
        let mut text = String::new();
        write_datum(form, Mode::Code, 0, &mut text)?;
        translated.push(if is_definition(form) {
            TopLevel::Definition(text)
        } else {
            TopLevel::Expression(text)
        });
    }
    Ok(translated)
}

/// The form a `(@doc "lines" form)` wraps.
fn documented(form: &Datum) -> Option<&Datum> {
    let DatumKind::List {
        items, tail: None, ..
    } = &form.kind
    else {
        return None;
    };
    match items.as_slice() {
        [head, doc, inner] if head.symbol() == Some("@doc") => {
            matches!(doc.kind, DatumKind::String(_)).then_some(inner)
        }
        _ => None,
    }
}

/// Whether a top-level form defines rather than computes: a defining head,
/// or a `begin` holding a definition.
fn is_definition(form: &Datum) -> bool {
    let DatumKind::List { items, .. } = &form.kind else {
        return false;
    };
    let Some(head) = items.first() else {
        return false;
    };
    let name = match &head.kind {
        DatumKind::Syntax(word) => word.name(),
        DatumKind::Symbol(name) => name.as_str(),
        DatumKind::Keyword(_)
        | DatumKind::String(_)
        | DatumKind::Character(_)
        | DatumKind::Boolean(_)
        | DatumKind::Number(_)
        | DatumKind::List { .. }
        | DatumKind::Vector(_)
        | DatumKind::Bytevector(_)
        | DatumKind::Prefixed { .. } => return false,
    };
    DEFINING_HEADS.contains(&name)
        || (name == "begin"
            && items[1..]
                .iter()
                .any(|item| is_definition(documented(item).unwrap_or(item))))
}

fn write_datum(
    datum: &Datum,
    mode: Mode,
    depth: usize,
    out: &mut String,
) -> Result<(), Untranslatable> {
    if depth > SOURCE_DEPTH {
        return Err(Untranslatable::TooDeep);
    }
    match &datum.kind {
        DatumKind::Symbol(name) => write_symbol(name, out),
        DatumKind::Syntax(word) => write_symbol(word.name(), out),
        DatumKind::Keyword(name) => {
            if mode == Mode::Code {
                out.push_str("(quote ");
                write_symbol(name, out);
                out.push(')');
            } else {
                write_symbol(name, out);
            }
        }
        DatumKind::String(text) => write_string(text, out),
        DatumKind::Character(character) => {
            // Chez reads `#\x<hex>` as that scalar value, whatever it is.
            let _ = write!(out, "#\\x{:x}", u32::from(*character));
        }
        DatumKind::Boolean(true) => out.push_str("#t"),
        DatumKind::Boolean(false) => out.push_str("#f"),
        DatumKind::Number(number) => {
            let _ = write!(out, "{number}");
        }
        DatumKind::List { items, tail, .. } => {
            let (head_mode, rest_mode) = list_modes(items, mode);
            out.push('(');
            for (at, item) in items.iter().enumerate() {
                if at > 0 {
                    out.push(' ');
                }
                let item_mode = if at == 0 { head_mode } else { rest_mode };
                write_datum(item, item_mode, depth + 1, out)?;
            }
            if let Some(tail) = tail {
                out.push_str(" . ");
                write_datum(tail, rest_mode, depth + 1, out)?;
            }
            out.push(')');
        }
        DatumKind::Vector(items) => {
            write_sequence("#(", items, mode, depth, out)?;
        }
        DatumKind::Bytevector(items) => {
            write_sequence("#vu8(", items, mode, depth, out)?;
        }
        DatumKind::Prefixed { prefix, datum } => {
            let (form, inner) = prefixed(*prefix, mode);
            out.push('(');
            out.push_str(form);
            out.push(' ');
            write_datum(datum, inner, depth + 1, out)?;
            out.push(')');
        }
    }
    Ok(())
}

/// A vector or bytevector literal: quoted in code (Steel does not evaluate
/// its items), its items data.
fn write_sequence(
    open: &str,
    items: &[Datum],
    mode: Mode,
    depth: usize,
    out: &mut String,
) -> Result<(), Untranslatable> {
    let quoted = mode == Mode::Code;
    if quoted {
        out.push_str("(quote ");
    }
    out.push_str(open);
    let item_mode = if quoted { Mode::Data } else { mode };
    for (at, item) in items.iter().enumerate() {
        if at > 0 {
            out.push(' ');
        }
        write_datum(item, item_mode, depth + 1, out)?;
    }
    out.push(')');
    if quoted {
        out.push(')');
    }
    Ok(())
}

/// The modes of a list's head and of the rest of its items: a long-form
/// quotation changes how its operand is read.
fn list_modes(items: &[Datum], mode: Mode) -> (Mode, Mode) {
    let head = items.first().and_then(|head| match &head.kind {
        DatumKind::Syntax(word) => Some(word.name()),
        DatumKind::Symbol(name) => Some(name.as_str()),
        DatumKind::Keyword(_)
        | DatumKind::String(_)
        | DatumKind::Character(_)
        | DatumKind::Boolean(_)
        | DatumKind::Number(_)
        | DatumKind::List { .. }
        | DatumKind::Vector(_)
        | DatumKind::Bytevector(_)
        | DatumKind::Prefixed { .. } => None,
    });
    let rest = match (mode, head) {
        (Mode::Code, Some("quote" | "syntax")) => Mode::Data,
        (Mode::Code, Some("quasiquote" | "quasisyntax")) => Mode::Quasi(1),
        (Mode::Quasi(depth), Some("quasiquote" | "quasisyntax")) => Mode::Quasi(depth + 1),
        (
            Mode::Quasi(1),
            Some("unquote" | "unquote-splicing" | "unsyntax" | "unsyntax-splicing"),
        ) => Mode::Code,
        (
            Mode::Quasi(depth),
            Some("unquote" | "unquote-splicing" | "unsyntax" | "unsyntax-splicing"),
        ) => Mode::Quasi(depth - 1),
        (mode, _) => mode,
    };
    (mode, rest)
}

/// The Chez form an abbreviation stands for, and how its operand is read.
fn prefixed(prefix: Prefix, mode: Mode) -> (&'static str, Mode) {
    let unquoted = |mode: Mode| match mode {
        Mode::Quasi(1) => Mode::Code,
        Mode::Quasi(depth) => Mode::Quasi(depth - 1),
        Mode::Code | Mode::Data => mode,
    };
    let quasi = |mode: Mode| match mode {
        Mode::Quasi(depth) => Mode::Quasi(depth + 1),
        Mode::Code => Mode::Quasi(1),
        Mode::Data => Mode::Data,
    };
    let quoted = |mode: Mode| match mode {
        Mode::Code => Mode::Data,
        Mode::Data | Mode::Quasi(_) => mode,
    };
    match prefix {
        Prefix::Quote => ("quote", quoted(mode)),
        Prefix::Syntax => ("syntax", quoted(mode)),
        Prefix::Quasiquote => ("quasiquote", quasi(mode)),
        Prefix::Quasisyntax => ("quasisyntax", quasi(mode)),
        Prefix::Unquote => ("unquote", unquoted(mode)),
        Prefix::UnquoteSplicing => ("unquote-splicing", unquoted(mode)),
        Prefix::Unsyntax => ("unsyntax", unquoted(mode)),
        Prefix::UnsyntaxSplicing => ("unsyntax-splicing", unquoted(mode)),
    }
}

/// A symbol: bare when Chez reads the spelling back as this symbol, between
/// bars otherwise (`|#:key|`, `|1+|`, `|#%name|`, `|.|`).
fn write_symbol(name: &str, out: &mut String) {
    if plain_symbol(name) {
        out.push_str(name);
        return;
    }
    out.push('|');
    for character in name.chars() {
        if matches!(character, '|' | '\\') {
            out.push('\\');
        }
        out.push(character);
    }
    out.push('|');
}

/// Whether Chez reads `name`, written bare, as the symbol `name`: ASCII
/// identifier characters only, and nothing that starts like a number or
/// one of Chez's `#` syntaxes.
fn plain_symbol(name: &str) -> bool {
    const SPECIAL: &str = "!$%&*/:<=>?^_~+-.";
    let mut characters = name.chars();
    let Some(first) = characters.next() else {
        return false;
    };
    let ordinary = |c: char| c.is_ascii_alphanumeric() || SPECIAL.contains(c);
    if !name.chars().all(ordinary) {
        return false;
    }
    match first {
        '0'..='9' => false,
        // `+`, `-`, `...`, `->x` are symbols; `+1`, `-.5`, `.5`, `.x` are not.
        '+' | '-' => match characters.next() {
            None => true,
            Some(second) => !second.is_ascii_digit() && second != '.',
        },
        '.' => name == "...",
        _ => true,
    }
}

/// A string literal Chez reads back as `text`.
fn write_string(text: &str, out: &mut String) {
    out.push('"');
    for character in text.chars() {
        match character {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            control if control.is_control() => {
                let _ = write!(out, "\\x{:x};", u32::from(control));
            }
            other => out.push(other),
        }
    }
    out.push('"');
}
