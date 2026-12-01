//! Steel datums as Chez source text.
//!
//! The reader ([`super::super::reader`]) reads a cell as Steel does; this
//! writes what it read back out in Chez's syntax, so Chez's own reader reads
//! the same data: symbols (between bars when Chez would read the spelling as
//! something else), numbers, strings, characters, booleans, lists, vectors,
//! bytevectors and the quotation forms.
//!
//! Two of Steel's forms are lowered here, because they are read whole:
//!
//! - a `define` or `lambda` with keyword or optional parameters becomes a
//!   lambda over a rest list, as Steel's expander lowers it
//!   (`expand_keyword_and_default_arguments` in
//!   vendor/steel-core/src/parser/expand_visitor.rs): the plain parameters
//!   before the first keyword or default stay, the rest list is checked
//!   against the declared counts (`%plist-validate-args`, failing with
//!   `Optional args - arity mismatch: <name>`), and each later parameter is
//!   read from it by the `%plist-*` procedures of `prelude/define.ss`;
//! - `set!` becomes `%set!`, which returns the previous value as Steel's does;
//! - a `define` inside a `begin` that stands where an expression does
//!   (`(display (begin (define x 1) x))`) defines a global, as on Steel,
//!   where Chez allows a definition only at the top level or in a body: it
//!   becomes `(%global-define (define ...))` (`prelude/define.ss`).
//!
//! Each of those helpers, and the rest list a lowered lambda takes, is
//! written as a gensym ([`helpers`]): the cells' environment binds the
//! helpers under them, and no Steel source spells one (a symbol is written
//! between bars, [`write_symbol`]; `string->symbol` interns), so a cell
//! neither calls nor rebinds them and a body cannot capture the rest list.
//!
//! A top-level `(require "module")` is refused as Steel's compiler refuses
//! a module it cannot find: none of Steel's modules exists on Chez.
//!
//! Steel evaluates a call's arguments left to right; Chez in no set order.
//! Where the front end knows a list is a call (its head names no syntax the
//! session has, and it stands where an expression does) and two or more of
//! its arguments do work, those are bound in order by `let*` first
//! ([`translate_in`]). Where it does not know (under a form whose shape it
//! does not read), the call is written as it is.
//!
//! Everything else (`struct`, `define-values`) reaches the prelude as
//! written. A `...` outside a macro is refused as Steel's compiler refuses
//! it, before anything runs.
//!
//! A keyword `#:name` is the symbol whose name is `#:name`, written `|#:name|`:
//! that is the value Steel itself passes for a keyword at run time (a
//! `SymbolV` named `#:name`, which the call contracts' `%contract-check`
//! reads), so the compatibility runtime finds keyword arguments where Steel's
//! lowered `define` does. In code a keyword is quoted, `'|#:name|`, since
//! Steel evaluates it to itself; inside a quotation it is the bare symbol.

use std::fmt::Write as _;

use super::super::limits::SOURCE_DEPTH;
use super::super::reader::{Datum, DatumKind, Prefix, ReadError, SyntaxWord};
use super::scope::{self, CellNames};

/// Why a cell has no Chez text.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Untranslatable {
    /// Steel's reader refuses the source.
    Read(ReadError),
    /// Steel's compiler refuses the cell before running it: the error it
    /// raises, as Steel renders it.
    Refused(String),
    /// The source nests deeper than the kernel compiles
    /// ([`SOURCE_DEPTH`]).
    TooDeep,
}

/// A cell as the prelude's `%cell-run` takes it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Translated {
    /// Each top-level form, as Chez text.
    pub(crate) forms: Vec<String>,
    pub(crate) names: CellNames,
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

/// The heads whose forms hold macro templates: nothing in them is lowered,
/// and `...` is theirs.
const TEMPLATE_HEADS: &[&str] = &[
    "define-syntax",
    "let-syntax",
    "letrec-syntax",
    "syntax-rules",
    "syntax-case",
    "define-macro",
];

/// The name Steel's lowering gives a function no `define` names.
const ANONYMOUS: &str = "anonymous function";

/// What the front end writes into a cell's code beside the cell's own
/// names, as the gensyms `prelude/define.ss` binds (`#{pretty unique}`, read
/// by Chez as the gensym with that unique name).
mod helpers {
    pub(super) const SET: &str = "#{%set! pa-kernel-%set!}";
    pub(super) const GLOBAL_DEFINE: &str = "#{%global-define pa-kernel-%global-define}";
    pub(super) const VALIDATE_ARGS: &str = "#{%plist-validate-args pa-kernel-%plist-validate-args}";
    pub(super) const GET_POSITIONAL: &str =
        "#{%plist-get-positional-arg pa-kernel-%plist-get-positional-arg}";
    pub(super) const GET_POSITIONAL_LIST: &str =
        "#{%plist-get-positional-arg-list pa-kernel-%plist-get-positional-arg-list}";
    pub(super) const TRY_GET_POSITIONAL: &str =
        "#{%plist-try-get-positional-arg pa-kernel-%plist-try-get-positional-arg}";
    pub(super) const GET_KEYWORD: &str = "#{%plist-get-kwarg pa-kernel-%plist-get-kwarg}";
    pub(super) const TRY_GET_KEYWORD: &str = "#{%plist-try-get pa-kernel-%plist-try-get}";
    pub(super) const ARITY_ERROR: &str = "#{%optional-arity-error pa-kernel-%optional-arity-error}";
    /// A lowered lambda's rest list: a local name, bound nowhere else.
    pub(super) const REST: &str = "#{%rest pa-kernel-%rest}";
}

/// [`translate_in`] with no syntax known: every list is written as it is.
#[cfg(test)]
pub(crate) fn translate(source: &str) -> Result<Translated, Untranslatable> {
    translate_in(source, None)
}

/// Reads `source` as Steel does and writes each top-level form as Chez text.
/// With `syntax` telling which heads name syntax (a macro or a special
/// form) in the session, a call's arguments are sequenced as Steel
/// evaluates them; without it every list is written as it is.
///
/// # Errors
/// [`Untranslatable::Read`] when Steel's reader refuses the source,
/// [`Untranslatable::Refused`] when Steel's compiler would,
/// [`Untranslatable::TooDeep`] when it nests past [`SOURCE_DEPTH`].
pub(crate) fn translate_in(
    source: &str,
    syntax: Option<&dyn Fn(&str) -> bool>,
) -> Result<Translated, Untranslatable> {
    let forms = super::super::reader::read(source).map_err(Untranslatable::Read)?;
    // `;;@doc` lines wrap the form after them as `(@doc "lines" form)`: the
    // form itself is what runs.
    let forms: Vec<&Datum> = forms
        .iter()
        .map(|form| scope::documented(form).unwrap_or(form))
        .collect();
    let mut translated = Vec::with_capacity(forms.len());
    for form in &forms {
        let mut writer = Writer {
            place: Place::Definition,
            syntax,
            ..Writer::default()
        };
        if let Some(module) = required_module(form) {
            // Steel's compiler resolves a module before the cell runs; no
            // module of Steel's exists on Chez.
            return Err(Untranslatable::Refused(format!(
                "Error: Generic: Unable to find builtin module: {module:?}"
            )));
        }
        writer.datum(form, Mode::Code, 0)?;
        translated.push(writer.out);
    }
    Ok(Translated {
        forms: translated,
        names: scope::cell_names(&forms),
    })
}

/// The module a top-level `(require "module")` names.
fn required_module(form: &Datum) -> Option<&str> {
    let DatumKind::List {
        items, tail: None, ..
    } = &form.kind
    else {
        return None;
    };
    match items.as_slice() {
        [head, module] if name_of(head) == Some("require") => match &module.kind {
            DatumKind::String(module) => Some(module),
            _ => None,
        },
        _ => None,
    }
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

/// Where a form stands, for the `define`s and calls in it.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
enum Place {
    /// Where Chez takes a definition: the top level, a body.
    Definition,
    /// An item of a `begin` that stands where an expression does.
    Begin,
    /// Where an expression does.
    Expression,
    /// A `let` form's bindings.
    Bindings,
    /// One binding, or a `cond` or `case` clause: its items from `from` on
    /// are expressions.
    Clause { from: usize },
    /// Inside a form whose shape the front end does not read.
    #[default]
    Unknown,
}

impl Place {
    /// Whether a list standing here is evaluated as an expression.
    fn evaluated(self) -> bool {
        match self {
            Place::Definition | Place::Begin | Place::Expression => true,
            Place::Bindings | Place::Clause { .. } | Place::Unknown => false,
        }
    }
}

#[derive(Default)]
struct Writer<'a> {
    /// Which heads name syntax in the session; `None` sequences no call.
    syntax: Option<&'a dyn Fn(&str) -> bool>,
    /// Where the datum written next stands: set by the form around it, and
    /// taken by [`Self::datum`].
    place: Place,
    out: String,
    /// The name of the `define` being written, as Steel's expander tracks
    /// it: set by each `define`, cleared when it ends (not restored).
    define_name: Option<String>,
    /// How many macro templates the datum being written is inside.
    templates: usize,
}

/// One parameter of a lambda whose parameters Steel lowers, after its plain
/// ones.
enum Parameter<'a> {
    /// `#:key name` or `#:key [name default]`.
    Keyword {
        keyword: &'a str,
        name: &'a Datum,
        default: Option<&'a Datum>,
    },
    Positional(&'a Datum),
    /// `[name default]`.
    Default(&'a Datum, &'a Datum),
    /// The rest parameter after a dot.
    Rest(&'a Datum),
}

impl Writer<'_> {
    fn datum(&mut self, datum: &Datum, mode: Mode, depth: usize) -> Result<(), Untranslatable> {
        if depth > SOURCE_DEPTH {
            return Err(Untranslatable::TooDeep);
        }
        let place = std::mem::take(&mut self.place);
        match &datum.kind {
            DatumKind::Symbol(name) => write_symbol(name, &mut self.out),
            DatumKind::Syntax(SyntaxWord::Ellipsis)
                if mode == Mode::Code && self.templates == 0 =>
            {
                return Err(Untranslatable::Refused(
                    "Error: UnexpectedToken: ...".to_string(),
                ));
            }
            DatumKind::Syntax(word) => write_symbol(word.name(), &mut self.out),
            DatumKind::Keyword(name) => {
                if mode == Mode::Code {
                    self.out.push_str("(quote ");
                    write_symbol(name, &mut self.out);
                    self.out.push(')');
                } else {
                    write_symbol(name, &mut self.out);
                }
            }
            DatumKind::String(text) => write_string(text, &mut self.out),
            DatumKind::Character(character) => {
                // Chez reads `#\x<hex>` as that scalar value, whatever it is.
                let _ = write!(self.out, "#\\x{:x}", u32::from(*character));
            }
            DatumKind::Boolean(true) => self.out.push_str("#t"),
            DatumKind::Boolean(false) => self.out.push_str("#f"),
            DatumKind::Number(number) => {
                // Steel reads the literal `-0.0` as `0.0`.
                let text = number.to_string();
                self.out
                    .push_str(if text == "-0.0" { "0.0" } else { &text });
            }
            DatumKind::List { items, tail, .. } => {
                let head = items.first().and_then(name_of);
                if mode == Mode::Code && self.templates == 0 {
                    match (head, tail) {
                        (Some("lambda"), None) if items.len() >= 2 => {
                            return self.lambda(&items[1], &items[2..], depth);
                        }
                        (Some("define"), None) if items.len() >= 2 => {
                            return self.placed_define(items, place, depth);
                        }
                        (Some("begin"), None) => return self.begin(items, place, depth),
                        (Some("set!"), None) if items.len() == 3 => {
                            self.out.push('(');
                            self.out.push_str(helpers::SET);
                            for item in &items[1..] {
                                self.out.push(' ');
                                self.datum(item, Mode::Code, depth + 1)?;
                            }
                            self.out.push(')');
                            return Ok(());
                        }
                        _ => {}
                    }
                }
                let template =
                    mode == Mode::Code && head.is_some_and(|head| TEMPLATE_HEADS.contains(&head));
                if template {
                    self.templates += 1;
                }
                let written = self.list(items, tail.as_deref(), mode, place, depth);
                if template {
                    self.templates -= 1;
                }
                written?;
            }
            DatumKind::Vector(items) => {
                self.sequence("#(", items, mode, depth)?;
            }
            DatumKind::Bytevector(items) => {
                self.sequence("#vu8(", items, mode, depth)?;
            }
            DatumKind::Prefixed { prefix, datum } => {
                let (form, inner) = prefixed(*prefix, mode);
                self.out.push('(');
                self.out.push_str(form);
                self.out.push(' ');
                self.datum(datum, inner, depth + 1)?;
                self.out.push(')');
            }
        }
        Ok(())
    }

    fn list(
        &mut self,
        items: &[Datum],
        tail: Option<&Datum>,
        mode: Mode,
        place: Place,
        depth: usize,
    ) -> Result<(), Untranslatable> {
        let code = mode == Mode::Code && self.templates == 0;
        if code && tail.is_none() && place.evaluated() && self.is_call(items) {
            return self.call(items, depth);
        }
        let (head_mode, rest_mode) = list_modes(items, mode);
        self.out.push('(');
        for (at, item) in items.iter().enumerate() {
            if at > 0 {
                self.out.push(' ');
            }
            if code {
                self.place = item_place(items, at, place);
            }
            let item_mode = if at == 0 { head_mode } else { rest_mode };
            self.datum(item, item_mode, depth + 1)?;
        }
        if let Some(tail) = tail {
            self.out.push_str(" . ");
            self.datum(tail, rest_mode, depth + 1)?;
        }
        self.out.push(')');
        Ok(())
    }

    /// Whether `items` is a call whose arguments need sequencing: its head
    /// a symbol naming no syntax, two or more of its arguments doing work.
    fn is_call(&self, items: &[Datum]) -> bool {
        let Some(syntax) = self.syntax else {
            return false;
        };
        let Some(DatumKind::Symbol(head)) = items.first().map(|head| &head.kind) else {
            return false;
        };
        !syntax(head) && items[1..].iter().filter(|item| works(item)).count() >= 2
    }

    /// `(f a ...)` with its arguments evaluated left to right: each up to
    /// the last that does work (a constant aside) bound in order by `let*`,
    /// then the call on the bound names.
    fn call(&mut self, items: &[Datum], depth: usize) -> Result<(), Untranslatable> {
        let last = items.iter().rposition(works).unwrap_or(0);
        let bound = |at: usize, item: &Datum| at <= last && !constant(item);
        self.out.push_str("(let* (");
        for (at, item) in items.iter().enumerate().skip(1) {
            if bound(at, item) {
                let _ = write!(self.out, "[%argument-{at} ");
                self.place = Place::Expression;
                self.datum(item, Mode::Code, depth + 1)?;
                self.out.push(']');
            }
        }
        self.out.push_str(") (");
        self.datum(&items[0], Mode::Code, depth + 1)?;
        for (at, item) in items.iter().enumerate().skip(1) {
            if bound(at, item) {
                let _ = write!(self.out, " %argument-{at}");
            } else {
                self.out.push(' ');
                self.place = Place::Expression;
                self.datum(item, Mode::Code, depth + 1)?;
            }
        }
        self.out.push_str("))");
        Ok(())
    }

    fn items(&mut self, items: &[Datum], depth: usize) -> Result<(), Untranslatable> {
        for item in items {
            self.out.push(' ');
            self.datum(item, Mode::Code, depth + 1)?;
        }
        Ok(())
    }

    /// A `define` standing at `place`.
    fn placed_define(
        &mut self,
        items: &[Datum],
        place: Place,
        depth: usize,
    ) -> Result<(), Untranslatable> {
        if place != Place::Begin {
            return self.define(items, depth);
        }
        self.out.push('(');
        self.out.push_str(helpers::GLOBAL_DEFINE);
        self.out.push(' ');
        self.define(items, depth)?;
        self.out.push(')');
        Ok(())
    }

    /// `(begin form ...)` standing at `place`: its forms stand where it does,
    /// or, where an expression does, as items of an expression's `begin`.
    fn begin(&mut self, items: &[Datum], place: Place, depth: usize) -> Result<(), Untranslatable> {
        self.out.push_str("(begin");
        for item in &items[1..] {
            self.place = match place {
                Place::Definition => Place::Definition,
                Place::Begin
                | Place::Expression
                | Place::Bindings
                | Place::Clause { .. }
                | Place::Unknown => Place::Begin,
            };
            self.out.push(' ');
            self.datum(item, Mode::Code, depth + 1)?;
        }
        self.out.push(')');
        Ok(())
    }

    /// A body's forms: each where Chez takes a definition.
    fn body(&mut self, forms: &[Datum], depth: usize) -> Result<(), Untranslatable> {
        for form in forms {
            self.out.push(' ');
            self.place = Place::Definition;
            self.datum(form, Mode::Code, depth + 1)?;
        }
        Ok(())
    }

    /// `(define ...)`: Steel names every lambda in it after it.
    fn define(&mut self, items: &[Datum], depth: usize) -> Result<(), Untranslatable> {
        let target = &items[1];
        // A curried `(define ((name . inner) . outer) body ...)` is, as Steel
        // lowers it, `(define (name . outer) (lambda inner body ...))`: the
        // function takes the outer parameters first.
        if let DatumKind::List {
            items: signature,
            tail,
            read_as,
        } = &target.kind
        {
            if let Some(DatumKind::List {
                items: inner,
                tail: inner_tail,
                read_as: inner_read_as,
            }) = signature.first().map(|head| &head.kind)
            {
                let Some(name) = inner.first() else {
                    return Err(Untranslatable::Refused(
                        "Error: BadSyntax: define: missing the function's name".to_string(),
                    ));
                };
                let mut lambda = vec![
                    Datum {
                        kind: DatumKind::Syntax(SyntaxWord::Lambda),
                        span: target.span,
                    },
                    Datum {
                        kind: DatumKind::List {
                            items: inner[1..].to_vec(),
                            tail: inner_tail.clone(),
                            read_as: *inner_read_as,
                        },
                        span: target.span,
                    },
                ];
                lambda.extend(items[2..].iter().cloned());
                let lambda = Datum {
                    kind: DatumKind::List {
                        items: lambda,
                        tail: None,
                        read_as: *read_as,
                    },
                    span: target.span,
                };
                let mut outer = vec![name.clone()];
                outer.extend(signature[1..].iter().cloned());
                let outer = Datum {
                    kind: DatumKind::List {
                        items: outer,
                        tail: tail.clone(),
                        read_as: *read_as,
                    },
                    span: target.span,
                };
                return self.define(&[items[0].clone(), outer, lambda], depth);
            }
        }
        let written = match &target.kind {
            // `(define (name . parameters) body ...)` is
            // `(define name (lambda parameters body ...))`.
            DatumKind::List {
                items: signature,
                tail,
                read_as,
            } if signature.first().and_then(name_of).is_some() => {
                let name = name_of(&signature[0]).unwrap_or_default().to_string();
                self.define_name = Some(name);
                let parameters = Datum {
                    kind: DatumKind::List {
                        items: signature[1..].to_vec(),
                        tail: tail.clone(),
                        read_as: *read_as,
                    },
                    span: target.span,
                };
                self.out.push_str("(define ");
                self.datum(&signature[0], Mode::Code, depth + 1)?;
                self.out.push(' ');
                self.lambda(&parameters, &items[2..], depth + 1)?;
                self.out.push(')');
                Ok(())
            }
            _ => {
                self.define_name = name_of(target).map(str::to_string);
                self.out.push_str("(define");
                self.items(&items[1..], depth)?;
                self.out.push(')');
                Ok(())
            }
        };
        self.define_name = None;
        written
    }

    /// `(lambda parameters body ...)`, lowered when a parameter is a keyword
    /// or has a default. Steel names the function after the `define` current
    /// once its body has been expanded, so a `define` in the body leaves it
    /// anonymous.
    fn lambda(
        &mut self,
        parameters: &Datum,
        body: &[Datum],
        depth: usize,
    ) -> Result<(), Untranslatable> {
        // The parameters, with a dotted list after them (`(a . (b c))`)
        // read as more of them.
        let (items, tail) = match &parameters.kind {
            DatumKind::List { items, tail, .. } => {
                let mut items: Vec<&Datum> = items.iter().collect();
                let mut tail = tail.as_deref();
                while let Some(DatumKind::List {
                    items: more,
                    tail: after,
                    ..
                }) = tail.map(|tail| &tail.kind)
                {
                    items.extend(more);
                    tail = after.as_deref();
                }
                (items, tail)
            }
            _ => (Vec::new(), Some(parameters)),
        };
        let lowered = items
            .iter()
            .any(|item| matches!(item.kind, DatumKind::Keyword(_) | DatumKind::List { .. }));
        if !lowered {
            self.out.push_str("(lambda ");
            if items.is_empty() {
                match tail {
                    Some(rest) => self.datum(rest, Mode::Data, depth + 1)?,
                    None => self.out.push_str("()"),
                }
            } else {
                self.out.push('(');
                for (at, item) in items.iter().enumerate() {
                    if at > 0 {
                        self.out.push(' ');
                    }
                    self.datum(item, Mode::Data, depth + 1)?;
                }
                if let Some(rest) = tail {
                    self.out.push_str(" . ");
                    self.datum(rest, Mode::Data, depth + 1)?;
                }
                self.out.push(')');
            }
            self.body(body, depth)?;
            self.out.push(')');
            return Ok(());
        }
        let plain = items
            .iter()
            .take_while(|item| !matches!(item.kind, DatumKind::Keyword(_) | DatumKind::List { .. }))
            .count();
        let lowering = Lowering::of(&items[plain..], tail)?;
        // The body first: the name is the one current after it.
        let mut body_text = std::mem::take(&mut self.out);
        self.body(body, depth)?;
        std::mem::swap(&mut self.out, &mut body_text);
        let function = self
            .define_name
            .clone()
            .unwrap_or_else(|| ANONYMOUS.to_string());
        if plain == 0 {
            let _ = write!(self.out, "(lambda {}", helpers::REST);
        } else {
            self.out.push_str("(lambda (");
            for item in &items[..plain] {
                self.datum(item, Mode::Data, depth + 1)?;
                self.out.push(' ');
            }
            let _ = write!(self.out, ". {})", helpers::REST);
        }
        let _ = write!(
            self.out,
            " (if ({} {} {} {} {} {} {})",
            helpers::VALIDATE_ARGS,
            helpers::REST,
            lowering.required_keywords,
            lowering.required_positional,
            lowering.optional_keywords,
            lowering.optional_positional,
            if tail.is_some() { "#t" } else { "#f" },
        );
        self.out.push_str(" ((lambda (");
        for (at, parameter) in lowering.parameters.iter().enumerate() {
            if at > 0 {
                self.out.push(' ');
            }
            let bound = match parameter {
                Parameter::Keyword { name, .. } => *name,
                Parameter::Positional(name)
                | Parameter::Rest(name)
                | Parameter::Default(name, _) => name,
            };
            self.datum(bound, Mode::Data, depth + 1)?;
        }
        self.out.push(')');
        self.out.push_str(&body_text);
        self.out.push(')');
        let mut positional = 0;
        for parameter in &lowering.parameters {
            self.out.push(' ');
            match parameter {
                Parameter::Keyword {
                    keyword,
                    default: Some(default),
                    ..
                } => {
                    let _ = write!(
                        self.out,
                        "({} {} (quote ",
                        helpers::TRY_GET_KEYWORD,
                        helpers::REST
                    );
                    write_symbol(keyword, &mut self.out);
                    self.out.push_str(") ");
                    self.datum(default, Mode::Code, depth + 1)?;
                    self.out.push(')');
                }
                Parameter::Keyword {
                    keyword,
                    default: None,
                    ..
                } => {
                    let _ = write!(
                        self.out,
                        "({} {} (quote ",
                        helpers::GET_KEYWORD,
                        helpers::REST
                    );
                    write_symbol(keyword, &mut self.out);
                    self.out.push_str(") (quote ");
                    write_symbol(&function, &mut self.out);
                    self.out.push_str("))");
                }
                Parameter::Positional(_) => {
                    let _ = write!(
                        self.out,
                        "({} {} {positional})",
                        helpers::GET_POSITIONAL,
                        helpers::REST
                    );
                    positional += 1;
                }
                Parameter::Default(_, default) => {
                    let _ = write!(
                        self.out,
                        "({} {} {positional} ",
                        helpers::TRY_GET_POSITIONAL,
                        helpers::REST
                    );
                    self.datum(default, Mode::Code, depth + 1)?;
                    self.out.push(')');
                    positional += 1;
                }
                Parameter::Rest(_) => {
                    let _ = write!(
                        self.out,
                        "({} {} {positional})",
                        helpers::GET_POSITIONAL_LIST,
                        helpers::REST
                    );
                    positional += 1;
                }
            }
        }
        let _ = write!(self.out, ") ({} ", helpers::ARITY_ERROR);
        write_string(&function, &mut self.out);
        self.out.push_str(")))");
        Ok(())
    }

    /// A vector or bytevector literal: quoted in code (Steel does not
    /// evaluate its items), its items data.
    fn sequence(
        &mut self,
        open: &str,
        items: &[Datum],
        mode: Mode,
        depth: usize,
    ) -> Result<(), Untranslatable> {
        let quoted = mode == Mode::Code;
        if quoted {
            self.out.push_str("(quote ");
        }
        self.out.push_str(open);
        let item_mode = if quoted { Mode::Data } else { mode };
        for (at, item) in items.iter().enumerate() {
            if at > 0 {
                self.out.push(' ');
            }
            self.datum(item, item_mode, depth + 1)?;
        }
        self.out.push(')');
        if quoted {
            self.out.push(')');
        }
        Ok(())
    }
}

/// A lowered lambda's parameters after its plain ones, in the order Steel
/// binds them (keywords first), and the counts its rest list is checked
/// against.
struct Lowering<'a> {
    parameters: Vec<Parameter<'a>>,
    required_keywords: usize,
    required_positional: usize,
    optional_keywords: usize,
    optional_positional: usize,
}

impl<'a> Lowering<'a> {
    /// Reads `items` (the parameters from the first keyword or default on)
    /// and the rest parameter as Steel's expander does, refusing what it
    /// refuses.
    fn of(items: &[&'a Datum], tail: Option<&'a Datum>) -> Result<Self, Untranslatable> {
        let bad = |message: &str| Untranslatable::Refused(format!("Error: BadSyntax: {message}"));
        let mut keywords = Vec::new();
        let mut positionals = Vec::new();
        let mut lowering = Lowering {
            parameters: Vec::new(),
            required_keywords: 0,
            required_positional: 0,
            optional_keywords: 0,
            optional_positional: 0,
        };
        let mut seen_default = false;
        let mut at = 0;
        while at < items.len() {
            let item = items[at];
            match &item.kind {
                DatumKind::Keyword(keyword) => {
                    let Some(&value) = items.get(at + 1) else {
                        return Err(bad(&format!(
                            "keyword arg missing variable name: {keyword}"
                        )));
                    };
                    if let DatumKind::List { items: pair, .. } = &value.kind {
                        let [name, default] = pair.as_slice() else {
                            return Err(bad("Missing default argument for keyword"));
                        };
                        lowering.optional_keywords += 1;
                        keywords.push(Parameter::Keyword {
                            keyword,
                            name,
                            default: Some(default),
                        });
                    } else {
                        lowering.required_keywords += 1;
                        keywords.push(Parameter::Keyword {
                            keyword,
                            name: value,
                            default: None,
                        });
                    }
                    at += 2;
                }
                DatumKind::List { items: pair, .. } => {
                    let [name, default] = pair.as_slice() else {
                        return Err(bad("malformed default argument"));
                    };
                    seen_default = true;
                    lowering.optional_positional += 1;
                    positionals.push(Parameter::Default(name, default));
                    at += 1;
                }
                _ => {
                    if seen_default {
                        return Err(bad(
                            "positional arg without default found after default argument",
                        ));
                    }
                    lowering.required_positional += 1;
                    positionals.push(Parameter::Positional(item));
                    at += 1;
                }
            }
        }
        if let Some(rest) = tail {
            positionals.push(Parameter::Rest(rest));
        }
        lowering.parameters = keywords;
        lowering.parameters.extend(positionals);
        Ok(lowering)
    }
}

/// The modes of a list's head and of the rest of its items: a long-form
/// quotation changes how its operand is read.
fn list_modes(items: &[Datum], mode: Mode) -> (Mode, Mode) {
    let head = items.first().and_then(name_of);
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

/// Where the item at `at` of the code list `items`, standing at `place`,
/// stands: the parts of the forms whose shape the front end reads (`if`,
/// `when`, `unless`, `and`, `or`, the `let` forms, `cond`, `case`), and
/// [`Place::Unknown`] under any other form or an unknown place. (A call's
/// arguments, a body's forms and a `begin`'s items are placed where they are
/// written.)
fn item_place(items: &[Datum], at: usize, place: Place) -> Place {
    match place {
        Place::Bindings => return Place::Clause { from: 1 },
        Place::Clause { from } if at >= from => return Place::Expression,
        Place::Clause { .. } | Place::Unknown => return Place::Unknown,
        Place::Definition | Place::Begin | Place::Expression => {}
    }
    if at == 0 {
        return Place::Unknown;
    }
    let named = matches!(
        items.get(1).map(|second| &second.kind),
        Some(DatumKind::Symbol(_))
    );
    match items.first().and_then(name_of) {
        Some("let" | "let*" | "letrec" | "letrec*") => {
            let bindings = if named { 2 } else { 1 };
            match at.cmp(&bindings) {
                std::cmp::Ordering::Less => Place::Unknown,
                std::cmp::Ordering::Equal => Place::Bindings,
                std::cmp::Ordering::Greater => Place::Definition,
            }
        }
        // A `when` or `unless` body is a `begin`'s, as Steel expands it.
        Some("when" | "unless") if at >= 2 => Place::Begin,
        Some("if" | "when" | "unless" | "and" | "or") => Place::Expression,
        Some("cond") => Place::Clause { from: 0 },
        Some("case") if at == 1 => Place::Expression,
        Some("case") => Place::Clause { from: 1 },
        _ => Place::Unknown,
    }
}

/// Whether a call's argument does work when evaluated: anything but a
/// constant, a symbol, a quotation or a lambda.
fn works(item: &Datum) -> bool {
    match &item.kind {
        DatumKind::List { items, .. } => !matches!(
            items.first().map(|head| &head.kind),
            Some(DatumKind::Syntax(SyntaxWord::Quote | SyntaxWord::Lambda))
        ),
        DatumKind::Prefixed { prefix, .. } => !matches!(prefix, Prefix::Quote),
        DatumKind::Symbol(_)
        | DatumKind::Syntax(_)
        | DatumKind::Keyword(_)
        | DatumKind::String(_)
        | DatumKind::Character(_)
        | DatumKind::Boolean(_)
        | DatumKind::Number(_)
        | DatumKind::Vector(_)
        | DatumKind::Bytevector(_) => false,
    }
}

/// Whether a call's argument is the same value wherever it is evaluated.
fn constant(item: &Datum) -> bool {
    !works(item) && !matches!(item.kind, DatumKind::Symbol(_) | DatumKind::Syntax(_))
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
pub(super) fn write_symbol(name: &str, out: &mut String) {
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
