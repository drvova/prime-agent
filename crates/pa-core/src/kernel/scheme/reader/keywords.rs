//! Keywords as the kernel spells them: `name:`.
//!
//! An identifier that ends in one colon, with something before it (`start:`,
//! `timeout-ms:`), stands for the keyword `#:name` wherever it is code, so
//! `(fs-read p start: 1)` passes the same keyword `(fs-read p #:start 1)`
//! did, and a kernel definition declares one the same way
//! (`(define/kw (fs-read path start: [start 1]) ...)`). Quoted it stays the
//! symbol it spells: `'start:` is a symbol, not a keyword. A lone `:`, a
//! word with its colon inside (`a:b`) or with two at its end (`a::`) is an
//! ordinary identifier. A keyword is never a variable, so `(define x: 1)`
//! or a `let` binding `x:` is refused as any other non-identifier is.
//!
//! The old spelling `#:name` is still read for one release; [`read_code`]
//! reports the first one so the front end can tell the cell once that it is
//! deprecated.

use super::{read, Datum, DatumKind, Prefix, ReadError};

/// A source read as code: its forms with every code-position `name:` read as
/// the keyword it spells.
pub(crate) struct Code {
    pub(crate) forms: Vec<Datum>,
    /// The first keyword spelled the old way (`#:name`), if any.
    pub(crate) old_spelling: Option<String>,
}

/// Reads `source` ([`read`]) and reads each code-position `name:` as the
/// keyword `#:name`.
///
/// # Errors
/// The reader's error.
pub(crate) fn read_code(source: &str) -> Result<Code, ReadError> {
    let mut forms = read(source)?;
    let old_spelling = keywords(&mut forms);
    Ok(Code {
        forms,
        old_spelling,
    })
}

/// The keyword (`#:name`, as the kernel holds it) the identifier `name`
/// spells when it stands in code: `name:` with a name before its one colon.
fn keyword_of(name: &str) -> Option<String> {
    let stem = name.strip_suffix(':')?;
    (!stem.is_empty() && !stem.ends_with(':')).then(|| format!("#:{stem}"))
}

/// How a keyword the kernel holds (`#:name`) is written: `name:`. Anything
/// else is written as it is.
pub(crate) fn spelled(keyword: &str) -> String {
    match keyword.strip_prefix("#:") {
        Some(stem) if !stem.is_empty() => format!("{stem}:"),
        _ => keyword.to_string(),
    }
}

/// How a datum is read: as code, as quoted data, or inside quasiquotations
/// at a depth (an unquote at depth 1 returns to code), as the front end
/// writes it (`chez/translate.rs`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Mode {
    Code,
    Data,
    Quasi(usize),
}

/// Rewrites every code-position `name:` in `forms` as its keyword, with a
/// stack of its own (no depth of nesting runs off the thread's). The first
/// keyword spelled `#:name`, anywhere.
fn keywords(forms: &mut [Datum]) -> Option<String> {
    let mut old = None;
    let mut stack: Vec<(&mut Datum, Mode)> =
        forms.iter_mut().map(|form| (form, Mode::Code)).collect();
    while let Some((datum, mode)) = stack.pop() {
        if let (Mode::Code, DatumKind::Symbol(name)) = (mode, &datum.kind) {
            if let Some(keyword) = keyword_of(name) {
                datum.kind = DatumKind::Keyword(keyword);
                continue;
            }
        }
        match &mut datum.kind {
            DatumKind::Keyword(name) => {
                if old.is_none() {
                    old = Some(name.clone());
                }
            }
            DatumKind::List { items, tail, .. } => {
                let rest = rest_mode(items.first(), mode);
                let mut items = items.iter_mut();
                if let Some(head) = items.next() {
                    stack.push((head, mode));
                }
                stack.extend(items.map(|item| (item, rest)));
                if let Some(tail) = tail {
                    stack.push((tail, rest));
                }
            }
            DatumKind::Vector(items) => {
                let inner = if mode == Mode::Code { Mode::Data } else { mode };
                stack.extend(items.iter_mut().map(|item| (item, inner)));
            }
            DatumKind::Prefixed { prefix, datum } => {
                stack.push((datum, prefixed(*prefix, mode)));
            }
            DatumKind::Symbol(_)
            | DatumKind::Syntax(_)
            | DatumKind::String(_)
            | DatumKind::Character(_)
            | DatumKind::Boolean(_)
            | DatumKind::Number(_)
            | DatumKind::Bytevector(_) => {}
        }
    }
    old
}

/// The mode of a list's items after its head: a long-form quotation changes
/// how its operand is read.
fn rest_mode(head: Option<&Datum>, mode: Mode) -> Mode {
    let head = head.and_then(|head| match &head.kind {
        DatumKind::Symbol(name) => Some(name.as_str()),
        DatumKind::Syntax(word) => Some(word.name()),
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
    match (mode, head) {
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
    }
}

/// The mode of an abbreviation's operand.
fn prefixed(prefix: Prefix, mode: Mode) -> Mode {
    match prefix {
        Prefix::Quote | Prefix::Syntax => match mode {
            Mode::Code => Mode::Data,
            Mode::Data | Mode::Quasi(_) => mode,
        },
        Prefix::Quasiquote | Prefix::Quasisyntax => match mode {
            Mode::Quasi(depth) => Mode::Quasi(depth + 1),
            Mode::Code => Mode::Quasi(1),
            Mode::Data => Mode::Data,
        },
        Prefix::Unquote | Prefix::UnquoteSplicing | Prefix::Unsyntax | Prefix::UnsyntaxSplicing => {
            match mode {
                Mode::Quasi(1) => Mode::Code,
                Mode::Quasi(depth) => Mode::Quasi(depth - 1),
                Mode::Code | Mode::Data => mode,
            }
        }
    }
}
