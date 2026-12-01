//! Datums from tokens, built as Steel's parser (`steel-parser` 0.8.3's
//! `Parser`) builds them, on an explicit stack.
//!
//! Steel's parser reads a list in a loop of its own and the datum after an
//! abbreviation (`'x`, `#'x`) by calling itself, and both keep state the
//! other reads: which quotations it is inside, how deep in quasiquotes, and
//! the `;;@doc` comments it has collected. That state decides two things
//! the datums show: a form after `;;@doc` comment lines is wrapped as
//! `(@doc "the lines" form)`, and whether a list is lowered into a special
//! form ([`ReadAs`]). Both are kept here as Steel keeps them, including
//! where they go wrong: a top-level `(quasiquote ...)` leaves its depth
//! counted, so every top-level list after it is data and no doc comment
//! wraps a form after it.

use super::datum::{Datum, DatumKind, Integer, Number, Prefix, ReadAs, Real, Span, SyntaxWord};
use super::lexer::{Lexer, Modifier, Paren, Token, TokenKind};
use super::{ReadError, ReadErrorKind};

/// Read every top-level datum in `source`, or the first error.
///
/// # Errors
///
/// The source is not one Steel's reader accepts.
pub(crate) fn read(source: &str) -> Result<Vec<Datum>, ReadError> {
    let mut reader = Reader {
        source,
        lexer: Lexer::new(source),
        frames: Vec::new(),
        groups: Vec::new(),
        loose_comments: Vec::new(),
        quote_seen: false,
        shorthand_quotes: 0,
        context: Vec::new(),
        quote_context: false,
        quasiquote_depth: 0,
        doc_lines: Vec::new(),
        collecting_docs: false,
        queued: None,
    };
    let mut forms = Vec::new();
    loop {
        if let Some(queued) = reader.queued.take() {
            forms.push(queued);
            continue;
        }
        reader.enter();
        match reader.datum()? {
            Some(datum) => forms.push(reader.leave(datum)),
            None => return Ok(forms),
        }
    }
}

/// Where Steel's parser is, as it records it: a payload is how many lists
/// deep (in the list loop that made the entry) the entry was made.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Context {
    /// A list headed by `quote`.
    Quote(usize),
    /// `'`
    QuoteTick(usize),
    /// A list headed by `unquote`.
    Unquote(usize),
    /// `,`
    UnquoteTick,
    /// A list headed by `quasiquote`.
    Quasiquote(usize),
    /// `` ` ``
    QuasiquoteTick,
    /// A list headed by `unquote-splicing`.
    UnquoteSplicing(usize),
    /// `,@`
    UnquoteSplicingTick,
}

/// A list being read.
struct ListFrame {
    open: Span,
    paren: Paren,
    modifier: Option<Modifier>,
    items: Vec<Datum>,
    /// How many items preceded the dot, and where the dot is.
    dot: Option<(usize, Span)>,
    /// `#;`s waiting for the datum they drop.
    comments: usize,
    /// How many lists deep it is in its list loop (0: the outermost).
    depth: usize,
}

/// An abbreviation waiting for its datum.
struct PrefixFrame {
    prefix: Prefix,
    span: Span,
    /// The `#;`s waiting for the datum they drop, latest last.
    comments: Vec<Span>,
    /// Steel's quote context before a `'`, put back after it.
    quote_context: bool,
}

enum Frame {
    List(ListFrame),
    Prefix(PrefixFrame),
}

struct Reader<'a> {
    source: &'a str,
    lexer: Lexer<'a>,
    frames: Vec<Frame>,
    /// The last token each list loop read, innermost last: an unclosed list
    /// is reported there.
    groups: Vec<Span>,
    /// The `#;`s at the top level waiting for the datum they drop.
    loose_comments: Vec<Span>,
    /// Whether the current list loop read a `quote` word.
    quote_seen: bool,
    /// How many `'`s are open.
    shorthand_quotes: usize,
    context: Vec<Context>,
    quote_context: bool,
    quasiquote_depth: isize,
    doc_lines: Vec<String>,
    collecting_docs: bool,
    /// A form held back by a doc comment on a `define-syntax`.
    queued: Option<Datum>,
}

impl Reader<'_> {
    /// Steel's parser starting to read one datum (at the top level, or
    /// after an abbreviation).
    fn enter(&mut self) {
        if !self.quote_seen && self.shorthand_quotes == 0 && self.context.is_empty() {
            self.quasiquote_depth = 0;
            self.doc_lines.clear();
        }
    }

    /// The datum Steel's parser returns for `datum`, once read: wrapped in
    /// the doc comment before it, if one was collected outside a quotation.
    /// A documented `define-syntax` is returned after its doc form, which
    /// takes its place.
    fn leave(&mut self, datum: Datum) -> Datum {
        if self.doc_lines.is_empty() || !self.context.is_empty() {
            return datum;
        }
        self.collecting_docs = false;
        let span = datum.span;
        let atom = |kind| Datum { kind, span };
        let doc = atom(DatumKind::String(self.doc_lines.join("\n")));
        self.doc_lines.clear();
        let macro_name = match &datum.kind {
            DatumKind::List { items, read_as, .. } => {
                let defines_syntax = match items.first().map(|head| &head.kind) {
                    Some(DatumKind::Syntax(SyntaxWord::DefineSyntax)) => true,
                    Some(DatumKind::Symbol(head)) => {
                        head == "define-syntax" && *read_as == ReadAs::Code
                    }
                    _ => false,
                };
                items
                    .get(1)
                    .and_then(Datum::symbol)
                    .filter(|_| defines_syntax)
                    .map(str::to_string)
            }
            _ => None,
        };
        let items = match macro_name {
            Some(name) => {
                self.queued = Some(datum);
                vec![
                    atom(DatumKind::Symbol("@doc".to_string())),
                    doc,
                    atom(DatumKind::Symbol("#%macro".to_string())),
                    atom(DatumKind::Symbol(name)),
                ]
            }
            None => vec![atom(DatumKind::Symbol("@doc".to_string())), doc, datum],
        };
        atom(DatumKind::List {
            items,
            tail: None,
            read_as: ReadAs::Data,
        })
    }

    /// Read until one top-level datum is complete: `None` at the end.
    fn datum(&mut self) -> Result<Option<Datum>, ReadError> {
        loop {
            let Some(token) = self.lexer.next() else {
                return self.end_of_input();
            };
            let token = token?;
            let mut completed = match self.frames.pop() {
                Some(Frame::List(frame)) => self.list_token(frame, token)?,
                Some(frame @ Frame::Prefix(_)) => {
                    self.frames.push(frame);
                    self.loose_token(token)?
                }
                None => self.loose_token(token)?,
            };
            // A datum completes whatever waits for it, which may complete
            // in turn (`'x` once `x` is read).
            while let Some(datum) = completed.take() {
                match self.frames.pop() {
                    None => {
                        if self.loose_comments.pop().is_none() {
                            return Ok(Some(datum));
                        }
                    }
                    Some(Frame::Prefix(mut frame)) => {
                        if frame.comments.pop().is_some() {
                            self.frames.push(Frame::Prefix(frame));
                        } else {
                            let inner = self.leave(datum);
                            completed = Some(self.close_prefix(&frame, inner));
                        }
                    }
                    Some(Frame::List(mut frame)) => {
                        frame.push(datum)?;
                        self.frames.push(Frame::List(frame));
                    }
                }
            }
        }
    }

    fn end_of_input(&mut self) -> Result<Option<Datum>, ReadError> {
        let unfinished = |span| {
            Err(ReadError {
                kind: ReadErrorKind::Syntax("unfinished commented-out expression".to_string()),
                span,
            })
        };
        match self.frames.last_mut() {
            Some(Frame::List(_)) => Err(ReadError {
                kind: ReadErrorKind::UnexpectedEof,
                span: self.groups.last().copied().unwrap_or_default(),
            }),
            Some(Frame::Prefix(frame)) => match frame.comments.pop() {
                Some(span) => unfinished(span),
                None => Err(ReadError {
                    kind: ReadErrorKind::UnexpectedEof,
                    span: frame.span,
                }),
            },
            None => match self.loose_comments.pop() {
                Some(span) => unfinished(span),
                None => Ok(None),
            },
        }
    }

    /// A token outside any list being read: at the top level, or where an
    /// abbreviation waits for its datum. Returns the datum it completes.
    fn loose_token(&mut self, token: Token) -> Result<Option<Datum>, ReadError> {
        let Token { kind, span } = token;
        Ok(match kind {
            TokenKind::Comment => {
                self.doc_comment(span);
                None
            }
            TokenKind::DatumComment => {
                match self.frames.last_mut() {
                    Some(Frame::Prefix(frame)) => frame.comments.push(span),
                    Some(Frame::List(_)) | None => self.loose_comments.push(span),
                }
                None
            }
            TokenKind::Prefix(prefix) => self.open_prefix(prefix, span, 0),
            TokenKind::Open(paren, modifier) => {
                self.quote_seen = false;
                self.groups.push(span);
                self.frames.push(Frame::List(ListFrame {
                    open: span,
                    paren,
                    modifier,
                    items: Vec::new(),
                    dot: None,
                    comments: 0,
                    depth: 0,
                }));
                None
            }
            TokenKind::Close(paren) => {
                return Err(ReadError {
                    kind: ReadErrorKind::UnexpectedChar(paren.close()),
                    span,
                });
            }
            TokenKind::Atom(kind) => Some(Datum { kind, span }),
        })
    }

    /// A token inside `frame`, the innermost list being read. Returns the
    /// datum it completes.
    fn list_token(
        &mut self,
        mut frame: ListFrame,
        token: Token,
    ) -> Result<Option<Datum>, ReadError> {
        let Token { kind, span } = token;
        if let Some(last) = self.groups.last_mut() {
            *last = span;
        }
        let refused = |message: &str| {
            Err(ReadError {
                kind: ReadErrorKind::Syntax(message.to_string()),
                span,
            })
        };
        let completed = match kind {
            TokenKind::Atom(DatumKind::Syntax(SyntaxWord::Dot)) => {
                if frame.dot.is_some() {
                    return refused("improper lists can only have a single dot");
                }
                if frame.items.is_empty() {
                    return refused("improper lists must have a car element before the dot");
                }
                match frame.modifier {
                    Some(Modifier::Vector) => {
                        return refused("vector literals cannot contain dots");
                    }
                    Some(Modifier::Bytes) => {
                        return refused("bytevector literals cannot contain dots");
                    }
                    None => {}
                }
                if frame.comments > 0 {
                    return refused("commented-out datum cannot start with a dot");
                }
                frame.dot = Some((frame.items.len(), span));
                None
            }
            TokenKind::Comment => None,
            TokenKind::DatumComment => {
                frame.comments += 1;
                None
            }
            TokenKind::Prefix(prefix) => {
                let depth = frame.depth;
                self.frames.push(Frame::List(frame));
                return Ok(self.open_prefix(prefix, span, depth));
            }
            TokenKind::Open(paren, modifier) => {
                let depth = frame.depth + 1;
                self.frames.push(Frame::List(frame));
                self.frames.push(Frame::List(ListFrame {
                    open: span,
                    paren,
                    modifier,
                    items: Vec::new(),
                    dot: None,
                    comments: 0,
                    depth,
                }));
                return Ok(None);
            }
            TokenKind::Close(paren) => return self.close_list(frame, paren, span).map(Some),
            TokenKind::Atom(kind) => {
                if kind == DatumKind::Syntax(SyntaxWord::Quote) {
                    self.quote_seen = true;
                }
                // A list's head can enter a quotation.
                if frame.items.is_empty() {
                    let depth = frame.depth;
                    match &kind {
                        DatumKind::Syntax(SyntaxWord::Quote) => {
                            let entry =
                                if matches!(self.context.as_slice(), [Context::QuoteTick(0)]) {
                                    Context::Quote(1)
                                } else {
                                    Context::Quote(depth)
                                };
                            self.context.push(entry);
                        }
                        DatumKind::Symbol(head) if head == "unquote" => {
                            self.context.push(Context::Unquote(depth));
                            self.quasiquote_step(-1);
                        }
                        DatumKind::Symbol(head) if head == "quasiquote" => {
                            self.context.push(Context::Quasiquote(depth));
                            self.quasiquote_step(1);
                        }
                        DatumKind::Symbol(head) if head == "unquote-splicing" => {
                            self.context.push(Context::UnquoteSplicing(depth));
                            self.quasiquote_step(-1);
                        }
                        _ => {}
                    }
                }
                Some(Datum { kind, span })
            }
        };
        self.frames.push(Frame::List(frame));
        Ok(completed)
    }

    /// Close `frame` at `close`, as Steel's list loop does: building it as
    /// code or as data by the quotation it is in.
    fn close_list(
        &mut self,
        frame: ListFrame,
        paren: Paren,
        close: Span,
    ) -> Result<Datum, ReadError> {
        if paren != frame.paren {
            return Err(ReadError {
                kind: ReadErrorKind::MismatchedParen(frame.paren.close()),
                span: close,
            });
        }
        let quoted = matches!(
            frame.items.first().map(|head| &head.kind),
            Some(DatumKind::Syntax(SyntaxWord::Quote))
        );
        let defines_syntax = matches!(
            frame.items.first().map(|head| &head.kind),
            Some(DatumKind::Syntax(SyntaxWord::DefineSyntax))
        );
        let read_as = if frame.depth > 0 {
            // A list closing inside a long-form quasiquote or unquote moves
            // the quasiquote depth.
            if let Some(Frame::List(outer)) = self.frames.last() {
                match outer.items.first().and_then(Datum::symbol) {
                    Some("unquote" | "unquote-splicing") => self.quasiquote_step(1),
                    Some("quasiquote") => self.quasiquote_step(-1),
                    _ => {}
                }
            }
            let below = frame.depth - 1;
            match self.context.last().copied() {
                Some(Context::Quote(at) | Context::Quasiquote(at)) => {
                    if below <= at {
                        self.context.pop();
                    }
                    let inside = matches!(
                        self.context.last(),
                        Some(
                            Context::Quasiquote(_)
                                | Context::QuasiquoteTick
                                | Context::Quote(_)
                                | Context::QuoteTick(_)
                        )
                    );
                    if quoted && !inside {
                        ReadAs::Code
                    } else {
                        ReadAs::Data
                    }
                }
                Some(Context::QuoteTick(_) | Context::QuasiquoteTick) => {
                    if quoted {
                        ReadAs::Code
                    } else {
                        ReadAs::Data
                    }
                }
                Some(Context::UnquoteTick | Context::UnquoteSplicingTick) | None => ReadAs::Code,
                Some(Context::Unquote(at) | Context::UnquoteSplicing(at)) => {
                    if below <= at {
                        self.context.pop();
                    }
                    ReadAs::Code
                }
            }
        } else {
            self.groups.pop();
            match self.context.last().copied() {
                Some(Context::QuoteTick(_) | Context::QuasiquoteTick) => ReadAs::Data,
                Some(Context::Quote(at)) => {
                    self.context.pop();
                    if at > 0 {
                        ReadAs::Data
                    } else {
                        ReadAs::Code
                    }
                }
                Some(
                    Context::Unquote(_)
                    | Context::UnquoteTick
                    | Context::Quasiquote(_)
                    | Context::UnquoteSplicing(_)
                    | Context::UnquoteSplicingTick,
                )
                | None => {
                    if self.quasiquote_depth > 0 && !defines_syntax {
                        ReadAs::Data
                    } else {
                        ReadAs::Code
                    }
                }
            }
        };
        frame.build(close, read_as)
    }

    /// Open an abbreviation found `depth` lists deep in its list loop.
    /// Returns the datum it completes at once: a form a doc comment held
    /// back is the next datum Steel's parser reads, wherever that is.
    fn open_prefix(&mut self, prefix: Prefix, span: Span, depth: usize) -> Option<Datum> {
        let quote_context = self.quote_context;
        match prefix {
            Prefix::Quote => {
                self.shorthand_quotes += 1;
                if self.quasiquote_depth == 0 {
                    self.quote_context = true;
                }
                self.context.push(Context::QuoteTick(depth));
            }
            Prefix::Quasiquote => {
                self.quasiquote_step(1);
                self.context.push(Context::QuasiquoteTick);
            }
            Prefix::Unquote => {
                self.quasiquote_step(-1);
                self.context.push(Context::UnquoteTick);
            }
            Prefix::UnquoteSplicing => {
                self.quasiquote_step(-1);
                self.context.push(Context::UnquoteSplicingTick);
            }
            Prefix::Syntax | Prefix::Quasisyntax | Prefix::Unsyntax | Prefix::UnsyntaxSplicing => {}
        }
        let frame = PrefixFrame {
            prefix,
            span,
            comments: Vec::new(),
            quote_context,
        };
        if let Some(queued) = self.queued.take() {
            return Some(self.close_prefix(&frame, queued));
        }
        self.frames.push(Frame::Prefix(frame));
        self.enter();
        None
    }

    /// The abbreviation `frame` with its datum, `inner`.
    fn close_prefix(&mut self, frame: &PrefixFrame, inner: Datum) -> Datum {
        match frame.prefix {
            Prefix::Quote => {
                self.shorthand_quotes -= 1;
                self.context.pop();
                self.quote_context = frame.quote_context;
            }
            Prefix::Quasiquote => {
                self.context.pop();
                self.quasiquote_step(-1);
            }
            Prefix::Unquote | Prefix::UnquoteSplicing => {
                self.context.pop();
                self.quasiquote_step(1);
            }
            Prefix::Syntax | Prefix::Quasisyntax | Prefix::Unsyntax | Prefix::UnsyntaxSplicing => {}
        }
        Datum {
            span: Span::new(frame.span.start, inner.span.end),
            kind: DatumKind::Prefixed {
                prefix: frame.prefix,
                datum: Box::new(inner),
            },
        }
    }

    /// Move the quasiquote depth by `step`, unless inside a quote.
    fn quasiquote_step(&mut self, step: isize) {
        if !self.quote_context {
            self.quasiquote_depth += step;
        }
    }

    /// A comment where Steel's parser collects doc comments: `;;@doc`
    /// starts collecting the comment lines after it, for the next datum.
    fn doc_comment(&mut self, span: Span) {
        let line = self.source[span.start..span.end].trim_start_matches(';');
        if self.doc_lines.is_empty() && !self.collecting_docs && line.starts_with("@doc") {
            self.collecting_docs = true;
            return;
        }
        if self.collecting_docs {
            if line.starts_with("@doc") {
                self.doc_lines.clear();
                return;
            }
            let line = line.strip_prefix(' ').unwrap_or(line);
            self.doc_lines
                .push(line.trim_end_matches(['\n', '\r']).to_string());
        }
    }
}

impl ListFrame {
    /// Add `datum` as the next item, or drop it for a `#;`.
    fn push(&mut self, datum: Datum) -> Result<(), ReadError> {
        let refused = |message: &str, span| {
            Err(ReadError {
                kind: ReadErrorKind::Syntax(message.to_string()),
                span,
            })
        };
        if let Some((before, _)) = self.dot {
            if before != self.items.len() {
                return refused("improper list must have a single cdr", datum.span);
            }
        }
        let byte = matches!(
            &datum.kind,
            DatumKind::Number(Number::Real(Real::Integer(Integer::Small(0..=255))))
        );
        if self.modifier == Some(Modifier::Bytes) && !byte {
            return refused(
                "bytevector literals can only contain integer literals in the 0-255 range",
                datum.span,
            );
        }
        if self.comments > 0 {
            self.comments -= 1;
            return Ok(());
        }
        self.items.push(datum);
        Ok(())
    }

    /// The tail after a dot, unless it is a list Steel's parser joins to the
    /// items before it (`(a . (b c))` is `(a b c)`): one it leaves a list,
    /// or an abbreviation other than `'`, which it reads as the list
    /// `(head datum)`.
    fn splice(&mut self, mut tail: Datum) -> Option<Box<Datum>> {
        if tail.stays_list() {
            if let DatumKind::List { items, tail, .. } = &mut tail.kind {
                self.items.append(items);
                return tail.take();
            }
        }
        match &mut tail.kind {
            DatumKind::Prefixed { prefix, datum } if *prefix != Prefix::Quote => {
                let start = tail.span.start;
                self.items.push(Datum {
                    kind: DatumKind::Symbol(prefix.form().to_string()),
                    span: Span::new(start, start + prefix.spelling().len()),
                });
                let inner = Datum {
                    kind: DatumKind::Boolean(false),
                    span: Span::default(),
                };
                self.items.push(std::mem::replace(&mut **datum, inner));
                None
            }
            _ => Some(Box::new(tail)),
        }
    }

    /// The datum the frame reads, closed at `close`.
    fn build(mut self, close: Span, read_as: ReadAs) -> Result<Datum, ReadError> {
        if self.comments > 0 {
            return Err(ReadError {
                kind: ReadErrorKind::Syntax("invalid datum comment".to_string()),
                span: self.open,
            });
        }
        let kind = match self.modifier {
            Some(Modifier::Vector) => DatumKind::Vector(self.items),
            Some(Modifier::Bytes) => DatumKind::Bytevector(self.items),
            None => {
                let tail = match self.dot {
                    Some((before, _)) if before + 1 == self.items.len() => {
                        self.items.pop().and_then(|tail| self.splice(tail))
                    }
                    Some((_, dot)) => {
                        return Err(ReadError {
                            kind: ReadErrorKind::Syntax(
                                "improper list must have a single cdr".to_string(),
                            ),
                            span: dot,
                        });
                    }
                    None => None,
                };
                DatumKind::List {
                    items: self.items,
                    tail,
                    read_as,
                }
            }
        };
        Ok(Datum {
            kind,
            span: Span::new(self.open.start, close.end),
        })
    }
}
