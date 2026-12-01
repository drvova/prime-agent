//! Which builtins a cell calls.
//!
//! A builtin is an identifier the cells' environment binds before any
//! kernel code loads (`chez/open_globals.txt`), not one of the dialect's
//! syntax words. A call is a list in code position
//! whose head is that name, unless the session defined the name itself at
//! top level, in this cell or an earlier one. Quoted and quasiquoted data
//! is not code (a call unquoted inside a quasiquotation is not counted).

use std::collections::{BTreeSet, HashSet};
use std::sync::LazyLock;

use super::super::reader::{self, Datum, DatumKind, Prefix};

/// The cells' builtins.
static OPEN_GLOBALS: LazyLock<HashSet<&'static str>> = LazyLock::new(|| {
    include_str!("../chez/open_globals.txt")
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .collect()
});

/// The builtins `code` calls, sorted, each once. `defined` holds the names
/// the session defined at top level in earlier cells; this cell's are added
/// to it. A cell the reader refuses calls nothing.
pub(super) fn builtins_called(code: &str, defined: &mut HashSet<String>) -> Vec<String> {
    let Ok(forms) = reader::read(code) else {
        return Vec::new();
    };
    defined.extend(forms.iter().filter_map(defined_name).map(str::to_string));
    let mut called = BTreeSet::new();
    let mut pending: Vec<&Datum> = forms.iter().collect();
    while let Some(datum) = pending.pop() {
        match &datum.kind {
            DatumKind::List { items, tail, .. } => {
                let head = items.first().and_then(name_of);
                if matches!(
                    head,
                    Some("quote" | "quasiquote" | "syntax" | "quasisyntax")
                ) {
                    continue;
                }
                // A syntax word (`define`, `if`) is a form, not a builtin.
                let identifier = items
                    .first()
                    .is_some_and(|first| matches!(first.kind, DatumKind::Symbol(_)));
                if let Some(builtin) = head.filter(|head| {
                    identifier && OPEN_GLOBALS.contains(head) && !defined.contains(*head)
                }) {
                    called.insert(builtin.to_string());
                }
                pending.extend(items.iter());
                pending.extend(tail.as_deref());
            }
            DatumKind::Prefixed { prefix, datum } => match prefix {
                Prefix::Unquote
                | Prefix::UnquoteSplicing
                | Prefix::Unsyntax
                | Prefix::UnsyntaxSplicing => pending.push(datum),
                Prefix::Quote | Prefix::Quasiquote | Prefix::Syntax | Prefix::Quasisyntax => {}
            },
            DatumKind::Symbol(_)
            | DatumKind::Syntax(_)
            | DatumKind::Keyword(_)
            | DatumKind::String(_)
            | DatumKind::Character(_)
            | DatumKind::Boolean(_)
            | DatumKind::Number(_)
            | DatumKind::Vector(_)
            | DatumKind::Bytevector(_) => {}
        }
    }
    called.into_iter().collect()
}

/// A datum's name, when it is an identifier or one of Steel's syntax words.
fn name_of(datum: &Datum) -> Option<&str> {
    match &datum.kind {
        DatumKind::Symbol(name) => Some(name),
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
    }
}

/// The name a top-level `(define name ...)` or `(define (name ...) ...)`
/// binds.
fn defined_name(form: &Datum) -> Option<&str> {
    let DatumKind::List { items, .. } = &form.kind else {
        return None;
    };
    match items.as_slice() {
        [head, target, ..] if name_of(head) == Some("define") => match &target.kind {
            DatumKind::List { items, .. } => items.first().and_then(name_of),
            DatumKind::Symbol(_)
            | DatumKind::Syntax(_)
            | DatumKind::Keyword(_)
            | DatumKind::String(_)
            | DatumKind::Character(_)
            | DatumKind::Boolean(_)
            | DatumKind::Number(_)
            | DatumKind::Vector(_)
            | DatumKind::Bytevector(_)
            | DatumKind::Prefixed { .. } => name_of(target),
        },
        _ => None,
    }
}
