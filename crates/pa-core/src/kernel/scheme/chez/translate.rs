//! Steel datums as Chez source text.
//!
//! The reader ([`super::super::reader`]) reads a cell as Steel does; this
//! writes what it read back out in Chez's syntax, so Chez's own reader reads
//! the same data: symbols (between bars when Chez would read the spelling as
//! something else), numbers, strings, characters, booleans, lists, vectors,
//! bytevectors and the quotation forms.
//!
//! A few forms are handed to the prelude in a shape it lowers, because they
//! are read whole:
//!
//! - a `define` or `lambda` with keyword or optional parameters becomes
//!   `(%lambda/kw "name" (parameter ...) body ...)`, which the macro of
//!   `prelude/define.ss` lowers as Steel's expander does
//!   (`expand_keyword_and_default_arguments` in steel-core 0.8.3
//!   `src/parser/expand_visitor.rs`); the front end checks the parameter
//!   list's shape first ([`check_parameters`]), refusing what Steel refuses,
//!   and names the function as Steel does (after the `define` current once
//!   its body is read, `anonymous function` otherwise);
//! - in a kernel source or a skill's ([`Dialect::Kernel`]), `(define/kw (name
//!   parameter ...) body ...)` is the prelude's `define/kw` macro; in a cell
//!   it is no name of the cell's;
//! - `set!` becomes `%set!`, which returns the previous value as Steel's does;
//! - a `define` inside a `begin` that stands where an expression does
//!   (`(display (begin (define x 1) x))`) defines a global, as on Steel,
//!   where Chez allows a definition only at the top level or in a body: it
//!   becomes `(%global-define (define ...))` (`prelude/define.ss`).
//!
//! Each of those helpers is written as a gensym ([`helpers`]): the cells'
//! environment binds the helpers under them, and no Steel source spells one
//! (a symbol is written between bars, [`write_symbol`]; `string->symbol`
//! interns), so a cell neither calls nor rebinds them.
//!
//! A top-level `(require "module")` is refused as Steel's compiler refuses
//! a module it cannot find: none of Steel's modules exists on Chez.
//!
//! Steel evaluates a call's arguments left to right; Chez in no set order.
//! The order is not the front end's: every form is expanded and put in
//! order where it runs (`prelude/core.ss` `%ordered-eval`), calls a macro
//! wrote included.
//!
//! Everything else (`struct`, `define-values`) reaches the prelude as
//! written. A `...` outside a macro is refused as Steel's compiler refuses
//! it, before anything runs.
//!
//! A keyword is written `name:` in code ([`read_code`]: quoted, `'name:` is
//! a symbol). The kernel holds it as the symbol whose name is `#:name`,
//! written `|#:name|`: the value Steel itself passed for a keyword at run
//! time, which the call contracts and the `%plist-*` procedures read. In
//! code a keyword is quoted, `'|#:name|`, since it evaluates to itself;
//! inside a quotation it is the bare symbol, and the printer writes it
//! `name:`. The old spelling `#:name` is read as the same keyword for one
//! release: a cell that spells one starts with a call of
//! `%semantics-notice` (subject `keyword`), which tells the kernel's first
//! such cell how it is written now.

use std::fmt::Write as _;

use super::super::limits::SOURCE_DEPTH;
use super::super::reader::{read_code, spelled, Datum, DatumKind, Prefix, ReadError, SyntaxWord};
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
    pub(super) const LAMBDA_KW: &str = "#{%lambda/kw pa-kernel-%lambda/kw}";
    pub(super) const DEFINE_KW: &str = "#{define/kw pa-kernel-define/kw}";
    pub(super) const SEMANTICS_NOTICE: &str =
        "#{%semantics-notice pa-kernel-%semantics-notice}";
}

/// Who wrote the source the front end reads.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Dialect {
    /// The kernel's own sources and a skill's: `define/kw` defines a
    /// function with keyword and optional parameters.
    Kernel,
    /// A cell (and `eval-string`): `define/kw` is not one of its names, and
    /// a keyword spelled `#:name` is told deprecated once per kernel.
    Cell,
}

/// Reads `source` as Steel does and writes each top-level form as Chez text.
///
/// # Errors
/// [`Untranslatable::Read`] when Steel's reader refuses the source,
/// [`Untranslatable::Refused`] when Steel's compiler would,
/// [`Untranslatable::TooDeep`] when it nests past [`SOURCE_DEPTH`].
pub(crate) fn translate(source: &str, dialect: Dialect) -> Result<Translated, Untranslatable> {
    let code = read_code(source).map_err(Untranslatable::Read)?;
    // `;;@doc` lines wrap the form after them as `(@doc "lines" form)`: the
    // form itself is what runs.
    let forms: Vec<&Datum> = code
        .forms
        .iter()
        .map(|form| scope::documented(form).unwrap_or(form))
        .collect();
    let mut translated = Vec::with_capacity(forms.len() + 1);
    if let (Dialect::Cell, Some(keyword)) = (dialect, &code.old_spelling) {
        let mut notice = format!("({} (quote keyword) ", helpers::SEMANTICS_NOTICE);
        write_string(keyword, &mut notice);
        notice.push(')');
        translated.push(notice);
    }
    for form in &forms {
        let mut writer = Writer {
            place: Place::Definition,
            dialect,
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
        names: scope::cell_names(&forms, dialect),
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

struct Writer {
    dialect: Dialect,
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

impl Default for Writer {
    fn default() -> Self {
        Writer {
            dialect: Dialect::Cell,
            place: Place::default(),
            out: String::new(),
            define_name: None,
            templates: 0,
        }
    }
}

impl Writer {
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
                        (Some("define/kw"), None) if self.dialect == Dialect::Kernel => {
                            return self.define_kw(items, depth);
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

    /// `(lambda parameters body ...)`, handed to `%lambda/kw` when a
    /// parameter is a keyword or has a default. Steel names the function
    /// after the `define` current once its body has been expanded, so a
    /// `define` in the body leaves it anonymous.
    fn lambda(
        &mut self,
        parameters: &Datum,
        body: &[Datum],
        depth: usize,
    ) -> Result<(), Untranslatable> {
        let (items, tail) = parameter_list(parameters);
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
        check_parameters(&items)?;
        // The body first: the name is the one current after it.
        let mut body_text = std::mem::take(&mut self.out);
        self.body(body, depth)?;
        std::mem::swap(&mut self.out, &mut body_text);
        let function = self
            .define_name
            .clone()
            .unwrap_or_else(|| ANONYMOUS.to_string());
        let _ = write!(self.out, "({} ", helpers::LAMBDA_KW);
        write_string(&function, &mut self.out);
        self.out.push(' ');
        self.parameters(&items, tail, depth)?;
        self.out.push_str(&body_text);
        self.out.push(')');
        Ok(())
    }

    /// `(define/kw (name parameter ...) body ...)` in a kernel or skill
    /// source: the `define/kw` macro (`prelude/define.ss`) under its gensym,
    /// with its parameters as `%lambda/kw` takes them.
    fn define_kw(&mut self, items: &[Datum], depth: usize) -> Result<(), Untranslatable> {
        let bad = || {
            Untranslatable::Refused(
                "Error: BadSyntax: define/kw: expected (define/kw (name parameter ...) body ...)"
                    .to_string(),
            )
        };
        let target = items.get(1).ok_or_else(bad)?;
        let DatumKind::List {
            items: signature,
            tail,
            read_as,
        } = &target.kind
        else {
            return Err(bad());
        };
        let name = signature.first().and_then(name_of).ok_or_else(bad)?;
        let parameters = Datum {
            kind: DatumKind::List {
                items: signature[1..].to_vec(),
                tail: tail.clone(),
                read_as: *read_as,
            },
            span: target.span,
        };
        let (parameters, rest) = parameter_list(&parameters);
        check_parameters(&parameters)?;
        // `(name . (parameter ...))`, the signature `(name parameter ...)`.
        let _ = write!(self.out, "({} (", helpers::DEFINE_KW);
        write_symbol(name, &mut self.out);
        self.out.push_str(" . ");
        self.define_name = Some(name.to_string());
        let written = self.parameters(&parameters, rest, depth).and_then(|()| {
            self.out.push(')');
            self.body(&items[2..], depth)
        });
        self.define_name = None;
        written?;
        self.out.push(')');
        Ok(())
    }

    /// A parameter list as `%lambda/kw` takes it: a keyword as its symbol
    /// (`#:key`), `[name default]` as `(name default)` with the default as
    /// code, any other parameter as data, the rest parameter after a dot.
    fn parameters(
        &mut self,
        items: &[&Datum],
        tail: Option<&Datum>,
        depth: usize,
    ) -> Result<(), Untranslatable> {
        if let (true, Some(rest)) = (items.is_empty(), tail) {
            return self.datum(rest, Mode::Data, depth + 1);
        }
        self.out.push('(');
        for (at, item) in items.iter().enumerate() {
            if at > 0 {
                self.out.push(' ');
            }
            match &item.kind {
                DatumKind::Keyword(keyword) => write_symbol(keyword, &mut self.out),
                DatumKind::List { items: pair, .. } if pair.len() == 2 => {
                    self.out.push('(');
                    self.datum(&pair[0], Mode::Data, depth + 1)?;
                    self.out.push(' ');
                    self.datum(&pair[1], Mode::Code, depth + 1)?;
                    self.out.push(')');
                }
                _ => self.datum(item, Mode::Data, depth + 1)?,
            }
        }
        if let Some(rest) = tail {
            self.out.push_str(" . ");
            self.datum(rest, Mode::Data, depth + 1)?;
        }
        self.out.push(')');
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

/// A parameter list's items, with a dotted list after them (`(a . (b c))`)
/// read as more of them, and its rest parameter.
fn parameter_list(parameters: &Datum) -> (Vec<&Datum>, Option<&Datum>) {
    match &parameters.kind {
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
    }
}

/// Refuses a parameter list with keyword or optional parameters that
/// Steel's expander refuses, with its error: from the first keyword or
/// default on, a keyword is followed by its name or `[name default]`, a
/// default is `[name default]`, and no plain parameter follows a default.
fn check_parameters(items: &[&Datum]) -> Result<(), Untranslatable> {
    let bad = |message: &str| Untranslatable::Refused(format!("Error: BadSyntax: {message}"));
    let plain = items
        .iter()
        .take_while(|item| !matches!(item.kind, DatumKind::Keyword(_) | DatumKind::List { .. }))
        .count();
    let items = &items[plain..];
    let mut seen_default = false;
    let mut at = 0;
    while at < items.len() {
        match &items[at].kind {
            DatumKind::Keyword(keyword) => {
                let Some(value) = items.get(at + 1) else {
                    return Err(bad(&format!(
                        "keyword arg missing variable name: {}",
                        spelled(keyword)
                    )));
                };
                if let DatumKind::List { items: pair, .. } = &value.kind {
                    if pair.len() != 2 {
                        return Err(bad("Missing default argument for keyword"));
                    }
                }
                at += 2;
            }
            DatumKind::List { items: pair, .. } => {
                if pair.len() != 2 {
                    return Err(bad("malformed default argument"));
                }
                seen_default = true;
                at += 1;
            }
            _ => {
                if seen_default {
                    return Err(bad(
                        "positional arg without default found after default argument",
                    ));
                }
                at += 1;
            }
        }
    }
    Ok(())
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
