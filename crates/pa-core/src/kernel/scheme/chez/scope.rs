//! What a cell's code names, for Steel's free-identifier check.
//!
//! Steel compiles a whole cell before it runs any of it, and refuses one
//! that references a name nothing binds, wherever the reference is (in a
//! function body never called too). Chez finds an unbound name only when
//! the reference runs; the kernel keeps Steel's check, worded as Chez words
//! an unbound variable (`Exception: variable x is not bound`). So the front end reads, from the cell as Steel's reader read it,
//! every name in code position that no form around it binds
//! ([`Reference`]), with the names the cell defines at top level and the
//! macros it defines; the prelude's `%cell-run` checks the references
//! against the sandbox before the cell runs (`prelude/core.ss`).
//!
//! The binding forms read here are Steel's: `define` (with keyword and
//! optional parameters; in a kernel or skill source, `define/kw` too),
//! `lambda`, `case-lambda`, the `let`s, `do`,
//! `define-values`, `struct`, and the bodies' internal definitions. A form
//! a macro heads binds what the macro says, which is not read here: each
//! reference carries the heads of the lists around it, and the prelude
//! passes over one inside a form a cell's macro heads.

use std::collections::HashSet;

use super::super::reader::{Datum, DatumKind, Prefix};
use super::translate::Dialect;

/// A name in code position that no form around it binds.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub(crate) struct Reference {
    pub(crate) name: String,
    /// The heads of the lists around it, innermost last, each once.
    pub(crate) heads: Vec<String>,
}

/// What the check needs of a cell.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct CellNames {
    /// In the order they appear, each once.
    pub(crate) references: Vec<Reference>,
    /// The names the cell defines at top level.
    pub(crate) defines: Vec<String>,
    /// The macros the cell defines at top level.
    pub(crate) macros: Vec<String>,
}

/// The names `forms` (a cell's top-level forms) reference, define and
/// define as macros.
pub(crate) fn cell_names(forms: &[&Datum], dialect: Dialect) -> CellNames {
    let mut walker = Walker {
        definer: dialect == Dialect::Kernel,
        ..Walker::default()
    };
    walker.scopes.push(HashSet::new());
    for form in forms {
        walker.define_names(form, Level::Top);
    }
    for form in forms {
        walker.code(form);
    }
    let mut seen = HashSet::new();
    walker
        .found
        .references
        .retain(|reference| seen.insert(reference.clone()));
    walker.found
}

/// The identifier a datum spells, a symbol or one of Steel's syntax words.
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

/// A list's items and tail.
fn list_of(datum: &Datum) -> Option<(&[Datum], Option<&Datum>)> {
    match &datum.kind {
        DatumKind::List { items, tail, .. } => Some((items, tail.as_deref())),
        _ => None,
    }
}

/// Where a definition is: at the cell's top level, or in a body.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Level {
    Top,
    Body,
}

#[derive(Default)]
struct Walker {
    /// The local scopes, outermost first; the first is the cell's top level.
    scopes: Vec<HashSet<String>>,
    /// The heads of the lists being walked.
    heads: Vec<String>,
    found: CellNames,
    /// Whether `define/kw` defines (a kernel or skill source); in a cell it
    /// is a name like any other, which nothing binds.
    definer: bool,
}

impl Walker {
    fn bound(&self, name: &str) -> bool {
        self.scopes.iter().any(|scope| scope.contains(name))
    }

    fn bind(&mut self, name: &str) {
        if let Some(scope) = self.scopes.last_mut() {
            scope.insert(name.to_string());
        }
    }

    fn reference(&mut self, name: &str) {
        if self.bound(name) {
            return;
        }
        let mut heads: Vec<String> = Vec::new();
        for head in &self.heads {
            if !heads.contains(head) {
                heads.push(head.clone());
            }
        }
        self.found.references.push(Reference {
            name: name.to_string(),
            heads,
        });
    }

    /// Binds the names `form` defines in the current scope (the cell's own
    /// at the top level, where they are also recorded).
    fn define_names(&mut self, form: &Datum, level: Level) {
        let form = documented(form).unwrap_or(form);
        let Some((items, _)) = list_of(form) else {
            return;
        };
        let Some(head) = items.first().and_then(name_of) else {
            return;
        };
        let mut names: Vec<String> = Vec::new();
        match head {
            "define/kw" if !self.definer => {}
            "define" | "define/contract" | "define/kw" => {
                let target = items.get(1);
                // `(define (f a) ...)`: the name is the signature's head.
                let target = target
                    .and_then(list_of)
                    .map_or(target, |(inner, _)| inner.first());
                names.extend(target.and_then(name_of).map(str::to_string));
            }
            "define-values" => {
                if let Some((bound, _)) = items.get(1).and_then(list_of) {
                    names.extend(bound.iter().filter_map(name_of).map(str::to_string));
                }
            }
            "struct" => names.extend(struct_names(items)),
            "define-syntax" | "define-macro" => {
                if let Some(name) = items.get(1).and_then(name_of) {
                    if level == Level::Top {
                        self.found.macros.push(name.to_string());
                    }
                    self.bind(name);
                }
            }
            "begin" => {
                for item in &items[1..] {
                    self.define_names(item, level);
                }
            }
            _ => {}
        }
        for name in names {
            self.bind(&name);
            if level == Level::Top {
                self.found.defines.push(name);
            }
        }
    }

    /// Walks `datum` as code.
    fn code(&mut self, datum: &Datum) {
        let datum = documented(datum).unwrap_or(datum);
        match &datum.kind {
            DatumKind::Symbol(name) => self.reference(name),
            DatumKind::Prefixed { prefix, datum } => match prefix {
                Prefix::Quote | Prefix::Syntax => {}
                Prefix::Quasiquote | Prefix::Quasisyntax => self.quasi(datum, 1),
                Prefix::Unquote
                | Prefix::UnquoteSplicing
                | Prefix::Unsyntax
                | Prefix::UnsyntaxSplicing => self.code(datum),
            },
            DatumKind::List { items, tail, .. } => self.list(items, tail.as_deref()),
            DatumKind::Syntax(_)
            | DatumKind::Keyword(_)
            | DatumKind::String(_)
            | DatumKind::Character(_)
            | DatumKind::Boolean(_)
            | DatumKind::Number(_)
            | DatumKind::Vector(_)
            | DatumKind::Bytevector(_) => {}
        }
    }

    fn codes(&mut self, items: &[Datum]) {
        for item in items {
            self.code(item);
        }
    }

    /// Walks a quasiquoted datum `depth` quasiquotes deep: only what is
    /// unquoted back to depth 0 is code.
    fn quasi(&mut self, datum: &Datum, depth: usize) {
        match &datum.kind {
            DatumKind::Prefixed { prefix, datum } => match prefix {
                Prefix::Quasiquote | Prefix::Quasisyntax => self.quasi(datum, depth + 1),
                Prefix::Unquote
                | Prefix::UnquoteSplicing
                | Prefix::Unsyntax
                | Prefix::UnsyntaxSplicing => {
                    if depth == 1 {
                        self.code(datum);
                    } else {
                        self.quasi(datum, depth - 1);
                    }
                }
                Prefix::Quote | Prefix::Syntax => self.quasi(datum, depth),
            },
            DatumKind::List { items, tail, .. } => {
                match (items.first().and_then(name_of), items.get(1)) {
                    (Some("unquote" | "unquote-splicing"), Some(inner)) if items.len() == 2 => {
                        if depth == 1 {
                            self.code(inner);
                        } else {
                            self.quasi(inner, depth - 1);
                        }
                    }
                    (Some("quasiquote"), Some(inner)) if items.len() == 2 => {
                        self.quasi(inner, depth + 1);
                    }
                    _ => {
                        for item in items {
                            self.quasi(item, depth);
                        }
                        if let Some(tail) = tail {
                            self.quasi(tail, depth);
                        }
                    }
                }
            }
            DatumKind::Vector(items) => {
                for item in items {
                    self.quasi(item, depth);
                }
            }
            DatumKind::Symbol(_)
            | DatumKind::Syntax(_)
            | DatumKind::Keyword(_)
            | DatumKind::String(_)
            | DatumKind::Character(_)
            | DatumKind::Boolean(_)
            | DatumKind::Number(_)
            | DatumKind::Bytevector(_) => {}
        }
    }

    /// Runs `walk` in a new scope.
    fn scoped(&mut self, walk: impl FnOnce(&mut Self)) {
        self.scopes.push(HashSet::new());
        walk(self);
        self.scopes.pop();
    }

    /// A body: its internal definitions bind throughout it.
    fn body(&mut self, items: &[Datum]) {
        for item in items {
            self.define_names(item, Level::Body);
        }
        self.codes(items);
    }

    fn list(&mut self, items: &[Datum], tail: Option<&Datum>) {
        let Some(first) = items.first() else {
            return;
        };
        let head = name_of(first).map(str::to_string);
        if let Some(head) = &head {
            if self.bound(head) {
                self.application(items, tail, Some(head));
                return;
            }
        }
        let rest = &items[1..];
        match head.as_deref() {
            // Data, macro templates and forms whose parts are not code.
            Some(
                "quote" | "syntax" | "define-syntax" | "define-macro" | "let-syntax"
                | "letrec-syntax" | "syntax-rules" | "syntax-case" | "require" | "provide"
                | "struct",
            ) => {}
            Some("quasiquote" | "quasisyntax") => {
                if let Some(inner) = rest.first() {
                    self.quasi(inner, 1);
                }
            }
            // In a cell, the definer is the only name the form references:
            // its parameters are not a call's arguments.
            Some("define/kw") if !self.definer => self.reference("define/kw"),
            Some("define" | "define/contract" | "define/kw") => self.define(rest),
            Some("define-values") => {
                if let Some((bound, _)) = rest.first().and_then(list_of) {
                    for name in bound.iter().filter_map(name_of) {
                        self.bind(name);
                    }
                }
                self.codes(rest.get(1..).unwrap_or_default());
            }
            Some("lambda") => {
                if let Some(parameters) = rest.first() {
                    self.lambda(parameters, &rest[1..]);
                }
            }
            Some("case-lambda") => {
                for clause in rest {
                    if let Some((parts, _)) = list_of(clause) {
                        if let Some(parameters) = parts.first() {
                            self.lambda(parameters, &parts[1..]);
                        }
                    }
                }
            }
            Some("let" | "%plain-let") => self.let_form(rest, Bindings::Parallel),
            Some("let*") => self.let_form(rest, Bindings::Sequential),
            Some("letrec" | "letrec*") => self.let_form(rest, Bindings::Recursive),
            Some("let-values" | "let*-values") => self.let_values(rest),
            Some("do") => self.do_form(rest),
            Some("case") => {
                if let Some(key) = rest.first() {
                    self.code(key);
                }
                for clause in rest.iter().skip(1) {
                    if let Some((parts, _)) = list_of(clause) {
                        self.codes(parts.get(1..).unwrap_or_default());
                    }
                }
            }
            // Forms whose parts Steel compiles in order, not as a call.
            Some("if" | "when" | "unless" | "begin" | "and" | "or" | "with-handler") => {
                self.in_order(rest, head.as_deref());
            }
            Some("cond") => {
                for clause in rest {
                    match list_of(clause) {
                        Some((parts, _)) => self.in_order(parts, head.as_deref()),
                        None => self.code(clause),
                    }
                }
            }
            Some("set!") => {
                self.codes(rest.get(1..).unwrap_or_default());
                if let Some(name) = rest.first().and_then(name_of) {
                    self.reference(name);
                }
            }
            _ => self.application(items, tail, head.as_deref()),
        }
    }

    /// A call (or a form this walk does not read): every item is code, and
    /// a symbol head is one of the heads around the items after it. Steel
    /// compiles a call's arguments before its function, so a free name among
    /// them is the one it reports.
    fn application(&mut self, items: &[Datum], tail: Option<&Datum>, head: Option<&str>) {
        if let Some(head) = head {
            self.heads.push(head.to_string());
        }
        self.codes(&items[1..]);
        if let Some(tail) = tail {
            self.code(tail);
        }
        if head.is_some() {
            self.heads.pop();
        }
        self.code(&items[0]);
    }

    /// `items` as code, in order, inside a form `head` heads.
    fn in_order(&mut self, items: &[Datum], head: Option<&str>) {
        if let Some(head) = head {
            self.heads.push(head.to_string());
        }
        self.codes(items);
        if head.is_some() {
            self.heads.pop();
        }
    }

    fn define(&mut self, rest: &[Datum]) {
        let Some(target) = rest.first() else {
            return;
        };
        if list_of(target).is_none() {
            if let Some(name) = name_of(target) {
                self.bind(name);
            }
            self.codes(&rest[1..]);
            return;
        }
        // `(define (name . parameters) body ...)`: every other name in the
        // signature is a parameter of the body. A signature without a name
        // at its head (`(define ((f a) b) ...)`) is not read: Chez refuses
        // the form when it runs.
        let mut parameters: Vec<&Datum> = Vec::new();
        if let Some((items, tail)) = list_of(target) {
            let Some(name) = items.first().and_then(name_of) else {
                return;
            };
            self.bind(name);
            parameters.extend(items.get(1..).unwrap_or_default());
            parameters.extend(tail);
        }
        self.scoped(|walker| {
            let defaults = walker.parameters(parameters.into_iter());
            walker.codes_of(&defaults);
            walker.body(&rest[1..]);
        });
    }

    fn codes_of(&mut self, items: &[&Datum]) {
        for item in items {
            self.code(item);
        }
    }

    /// Binds a parameter list's names in the current scope and returns its
    /// default expressions (`[name default]`).
    fn parameters<'a>(&mut self, parameters: impl Iterator<Item = &'a Datum>) -> Vec<&'a Datum> {
        let mut defaults = Vec::new();
        for parameter in parameters {
            match list_of(parameter) {
                Some((items, _)) => {
                    if let Some(name) = items.first().and_then(name_of) {
                        self.bind(name);
                    }
                    defaults.extend(items.get(1..).unwrap_or_default());
                }
                None => {
                    if let Some(name) = name_of(parameter) {
                        self.bind(name);
                    }
                }
            }
        }
        defaults
    }

    fn lambda(&mut self, parameters: &Datum, body: &[Datum]) {
        self.scoped(|walker| {
            let defaults = match list_of(parameters) {
                Some((items, tail)) => walker.parameters(items.iter().chain(tail)),
                None => walker.parameters(std::iter::once(parameters)),
            };
            walker.codes_of(&defaults);
            walker.body(body);
        });
    }

    fn let_form(&mut self, rest: &[Datum], bindings: Bindings) {
        // A named let: `(let loop ((v init) ...) body ...)`.
        let (name, rest) = match rest.first().and_then(name_of) {
            Some(name) => (Some(name), &rest[1..]),
            None => (None, rest),
        };
        let Some(first) = rest.first() else {
            return;
        };
        let pairs: Vec<(Option<&str>, Option<&Datum>)> =
            list_of(first).map_or_else(Vec::new, |(items, _)| {
                items
                    .iter()
                    .map(|binding| match list_of(binding) {
                        Some((parts, _)) => (parts.first().and_then(name_of), parts.get(1)),
                        None => (name_of(binding), None),
                    })
                    .collect()
            });
        self.scoped(|walker| {
            match bindings {
                Bindings::Parallel => {
                    for (_, init) in &pairs {
                        walker.codes_of(&init.iter().copied().collect::<Vec<_>>());
                    }
                    for (variable, _) in &pairs {
                        walker.bind_optional(*variable);
                    }
                }
                Bindings::Sequential => {
                    for (variable, init) in &pairs {
                        walker.codes_of(&init.iter().copied().collect::<Vec<_>>());
                        walker.bind_optional(*variable);
                    }
                }
                Bindings::Recursive => {
                    for (variable, _) in &pairs {
                        walker.bind_optional(*variable);
                    }
                    for (_, init) in &pairs {
                        walker.codes_of(&init.iter().copied().collect::<Vec<_>>());
                    }
                }
            }
            walker.bind_optional(name);
            walker.body(&rest[1..]);
        });
    }

    fn bind_optional(&mut self, name: Option<&str>) {
        if let Some(name) = name {
            self.bind(name);
        }
    }

    fn let_values(&mut self, rest: &[Datum]) {
        let Some((bindings, _)) = rest.first().and_then(list_of) else {
            return;
        };
        self.scoped(|walker| {
            for binding in bindings {
                if let Some((parts, _)) = list_of(binding) {
                    walker.codes(parts.get(1..).unwrap_or_default());
                    if let Some(formals) = parts.first() {
                        walker.parameters(
                            match list_of(formals) {
                                Some((items, tail)) => items.iter().chain(tail).collect::<Vec<_>>(),
                                None => vec![formals],
                            }
                            .into_iter(),
                        );
                    }
                }
            }
            walker.body(&rest[1..]);
        });
    }

    fn do_form(&mut self, rest: &[Datum]) {
        let specs: Vec<&[Datum]> =
            rest.first()
                .and_then(list_of)
                .map_or_else(Vec::new, |(items, _)| {
                    items
                        .iter()
                        .filter_map(list_of)
                        .map(|(parts, _)| parts)
                        .collect()
                });
        for spec in &specs {
            self.codes(spec.get(1..2).unwrap_or_default());
        }
        self.scoped(|walker| {
            for spec in &specs {
                walker.bind_optional(spec.first().and_then(name_of));
            }
            for spec in &specs {
                walker.codes(spec.get(2..).unwrap_or_default());
            }
            walker.codes(rest.get(1..).unwrap_or_default());
        });
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Bindings {
    /// `let`: the inits see none of the variables.
    Parallel,
    /// `let*`: each init sees the variables before it.
    Sequential,
    /// `letrec`: every init sees every variable.
    Recursive,
}

/// The names `(struct name (field ...) option ...)` defines.
fn struct_names(items: &[Datum]) -> Vec<String> {
    let Some(name) = items.get(1).and_then(name_of) else {
        return Vec::new();
    };
    let fields: Vec<&str> = items
        .get(2)
        .and_then(list_of)
        .map_or_else(Vec::new, |(fields, _)| {
            fields.iter().filter_map(name_of).collect()
        });
    let mutable = items[3.min(items.len())..]
        .iter()
        .any(|option| matches!(&option.kind, DatumKind::Keyword(word) if word == "#:mutable"));
    let mut names = vec![name.to_string(), format!("{name}?")];
    names.extend(fields.iter().map(|field| format!("{name}-{field}")));
    if mutable {
        names.extend(fields.iter().map(|field| format!("set-{name}-{field}!")));
    }
    names
}

/// The form a `(@doc "lines" form)` wraps.
pub(super) fn documented(form: &Datum) -> Option<&Datum> {
    let (items, None) = list_of(form)? else {
        return None;
    };
    match items {
        [head, doc, inner] if name_of(head) == Some("@doc") => {
            matches!(doc.kind, DatumKind::String(_)).then_some(inner)
        }
        _ => None,
    }
}
