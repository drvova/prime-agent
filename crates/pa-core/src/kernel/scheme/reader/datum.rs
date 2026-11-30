//! What the reader returns: datums, each with the byte span of its text.

use std::fmt;

/// Byte offsets into the source: `start..end`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub(crate) struct Span {
    pub(crate) start: usize,
    pub(crate) end: usize,
}

impl Span {
    pub(crate) fn new(start: usize, end: usize) -> Self {
        Self { start, end }
    }

    /// The 1-based line and column (in characters) where the span starts in
    /// `source`, the text it was read from.
    pub(crate) fn line_column(self, source: &str) -> (usize, usize) {
        let before = &source[..self.start.min(source.len())];
        let line = before.matches('\n').count() + 1;
        let column = before
            .rsplit_once('\n')
            .map_or(before, |(_, last)| last)
            .chars()
            .count()
            + 1;
        (line, column)
    }
}

/// A datum and the text it was read from.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Datum {
    pub(crate) kind: DatumKind,
    pub(crate) span: Span,
}

/// What a datum is. Steel's lexer classifies some words as its own syntax
/// rather than as identifiers; they are [`DatumKind::Syntax`], so a symbol is
/// always a plain identifier.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum DatumKind {
    /// An identifier, `|escaped|` ones with their escapes decoded.
    Symbol(String),
    /// A word Steel's lexer reads as its own syntax (`define`, `fn`, `...`).
    Syntax(SyntaxWord),
    /// `#:name`, with its `#:`.
    Keyword(String),
    /// A string literal (`"..."` or a `#<<` here string), escapes decoded.
    String(String),
    Character(char),
    Boolean(bool),
    Number(Number),
    /// A list in `()`, `[]` or `{}`; `tail` is the datum after a dot.
    List {
        items: Vec<Datum>,
        tail: Option<Box<Datum>>,
        read_as: ReadAs,
    },
    /// `#(...)`.
    Vector(Vec<Datum>),
    /// `#u8(...)`: each item an integer from 0 to 255.
    Bytevector(Vec<Datum>),
    /// `'x`, `` `x ``, `,x`, `,@x`, `#'x`, `` #`x ``, `#,x`, `#,@x`.
    Prefixed {
        prefix: Prefix,
        datum: Box<Datum>,
    },
}

/// How Steel's parser builds a list it closes: as code, lowered into the
/// special form its head names (`define`, `lambda`, `if`, ...), or as data,
/// left a list. Inside a quotation a list is data; so is every top-level form
/// after a long-form `(quasiquote ...)` whose depth Steel's parser loses
/// track of. Code that reads Steel's parsed forms (the call contracts) sees a
/// definition only where its list is code.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ReadAs {
    Code,
    Data,
}

/// The words Steel's lexer reads as syntax rather than identifiers, each
/// with every spelling it accepts.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum SyntaxWord {
    /// `.`, outside the place in a list where it marks the tail.
    Dot,
    If,
    /// `define`, `defn`, `#%define`.
    Define,
    Let,
    /// `%plain-let`.
    PlainLet,
    /// `return!`.
    Return,
    Begin,
    /// `lambda`, `fn`, `#%plain-lambda`, `λ`.
    Lambda,
    Quote,
    SyntaxRules,
    DefineSyntax,
    /// `...`.
    Ellipsis,
    /// `set!`.
    Set,
    Require,
}

impl SyntaxWord {
    /// The symbol Steel makes of the word as a value: `'fn` is `lambda`.
    pub(crate) fn name(self) -> &'static str {
        match self {
            Self::Dot => ".",
            Self::If => "if",
            Self::Define => "define",
            Self::Let => "let",
            Self::PlainLet => "%plain-let",
            Self::Return => "return!",
            Self::Begin => "begin",
            Self::Lambda => "lambda",
            Self::Quote => "quote",
            Self::SyntaxRules => "syntax-rules",
            Self::DefineSyntax => "define-syntax",
            Self::Ellipsis => "...",
            Self::Set => "set!",
            Self::Require => "require",
        }
    }
}

/// A reader abbreviation and the form it stands for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Prefix {
    /// `'`
    Quote,
    /// `` ` ``
    Quasiquote,
    /// `,`
    Unquote,
    /// `,@`
    UnquoteSplicing,
    /// `#'`
    Syntax,
    /// `` #` ``
    Quasisyntax,
    /// `#,`
    Unsyntax,
    /// `#,@`
    UnsyntaxSplicing,
}

impl Prefix {
    /// The head of the form the abbreviation stands for, as Steel's parser
    /// names it: `#,` is always `#%unsyntax`. Steel also names an unquote
    /// outside any quasiquote `#%unquote` (and `#%unquote-splicing`), in the
    /// abbreviation and in the long form alike; that is code that fails
    /// either way, and the name is left to the front end that expands it.
    pub(crate) fn form(self) -> &'static str {
        match self {
            Self::Quote => "quote",
            Self::Quasiquote => "quasiquote",
            Self::Unquote => "unquote",
            Self::UnquoteSplicing => "unquote-splicing",
            Self::Syntax => "syntax",
            Self::Quasisyntax => "quasisyntax",
            Self::Unsyntax => "#%unsyntax",
            Self::UnsyntaxSplicing => "#%unsyntax-splicing",
        }
    }

    /// The abbreviation as written.
    pub(crate) fn spelling(self) -> &'static str {
        match self {
            Self::Quote => "'",
            Self::Quasiquote => "`",
            Self::Unquote => ",",
            Self::UnquoteSplicing => ",@",
            Self::Syntax => "#'",
            Self::Quasisyntax => "#`",
            Self::Unsyntax => "#,",
            Self::UnsyntaxSplicing => "#,@",
        }
    }
}

/// A number literal, as Steel's lexer classifies it.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Number {
    Real(Real),
    /// `a+bi`.
    Rectangular(Real, Real),
    /// `magnitude@angle`.
    Polar(Real, Real),
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Real {
    Integer(Integer),
    /// `numerator/denominator`, unreduced; the denominator is never zero.
    Rational(Integer, Integer),
    Float(f64),
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Integer {
    /// One that fits a machine word.
    Small(isize),
    /// One that does not, in decimal digits after an optional `-`.
    Big(String),
}

impl Datum {
    /// The symbol's name, when the datum is an identifier.
    pub(crate) fn symbol(&self) -> Option<&str> {
        match &self.kind {
            DatumKind::Symbol(name) => Some(name),
            _ => None,
        }
    }

    /// Whether Steel's parser leaves the datum a list: a list it reads as
    /// data, or one whose head names no special form it lowers.
    pub(crate) fn stays_list(&self) -> bool {
        let DatumKind::List { items, read_as, .. } = &self.kind else {
            return false;
        };
        let special = items.first().is_some_and(|head| match &head.kind {
            DatumKind::Syntax(word) => !matches!(word, SyntaxWord::Dot | SyntaxWord::Ellipsis),
            DatumKind::Symbol(name) => [
                "if",
                "define",
                "let",
                "%plain-let",
                "quote",
                "return!",
                "require",
                "set!",
                "begin",
                "lambda",
                "fn",
                "λ",
                "define-syntax",
                "syntax-rules",
            ]
            .contains(&name.as_str()),
            DatumKind::Keyword(_)
            | DatumKind::String(_)
            | DatumKind::Character(_)
            | DatumKind::Boolean(_)
            | DatumKind::Number(_)
            | DatumKind::List { .. }
            | DatumKind::Vector(_)
            | DatumKind::Bytevector(_)
            | DatumKind::Prefixed { .. } => false,
        });
        *read_as == ReadAs::Data || !special
    }
}

/// Datums nest as deep as their source; dropping one walks its children
/// with a stack of its own, so no depth of nesting runs off the thread's.
impl Drop for Datum {
    fn drop(&mut self) {
        let mut children: Vec<Datum> = Vec::new();
        let take = |kind: &mut DatumKind, children: &mut Vec<Datum>| match kind {
            DatumKind::List { items, tail, .. } => {
                children.append(items);
                if let Some(tail) = tail.take() {
                    children.push(*tail);
                }
            }
            DatumKind::Vector(items) | DatumKind::Bytevector(items) => children.append(items),
            DatumKind::Prefixed { datum, .. } => {
                children.push(std::mem::replace(
                    &mut **datum,
                    Datum {
                        kind: DatumKind::Boolean(false),
                        span: Span::default(),
                    },
                ));
            }
            DatumKind::Symbol(_)
            | DatumKind::Syntax(_)
            | DatumKind::Keyword(_)
            | DatumKind::String(_)
            | DatumKind::Character(_)
            | DatumKind::Boolean(_)
            | DatumKind::Number(_) => {}
        };
        take(&mut self.kind, &mut children);
        while let Some(mut child) = children.pop() {
            take(&mut child.kind, &mut children);
        }
    }
}

/// Written as Steel's parser writes the form back (its `ExprKind`'s
/// display): brackets as parentheses, abbreviations as their forms, strings
/// between quotes without escaping.
impl fmt::Display for Datum {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        let joined = |formatter: &mut fmt::Formatter<'_>, items: &[Datum]| {
            for (at, item) in items.iter().enumerate() {
                if at > 0 {
                    formatter.write_str(" ")?;
                }
                write!(formatter, "{item}")?;
            }
            Ok(())
        };
        match &self.kind {
            DatumKind::Symbol(name) | DatumKind::Keyword(name) => formatter.write_str(name),
            DatumKind::Syntax(word) => formatter.write_str(word.name()),
            DatumKind::String(text) => write!(formatter, "\"{text}\""),
            DatumKind::Character(character) => match character {
                ' ' => formatter.write_str("#\\space"),
                '\0' => formatter.write_str("#\\null"),
                '\t' => formatter.write_str("#\\tab"),
                '\n' => formatter.write_str("#\\newline"),
                '\r' => formatter.write_str("#\\return"),
                other if other.escape_debug().len() <= 2 => write!(formatter, "#\\{other}"),
                other => write!(formatter, "#\\u{:04x}", u32::from(*other)),
            },
            DatumKind::Boolean(value) => write!(formatter, "#{value}"),
            DatumKind::Number(number) => write!(formatter, "{number}"),
            DatumKind::List { items, tail, .. } => {
                formatter.write_str("(")?;
                match tail {
                    None => joined(formatter, items)?,
                    Some(tail) => {
                        for item in items {
                            write!(formatter, "{item} ")?;
                        }
                        write!(formatter, ". {tail}")?;
                    }
                }
                formatter.write_str(")")
            }
            DatumKind::Vector(items) => {
                formatter.write_str("#(")?;
                joined(formatter, items)?;
                formatter.write_str(")")
            }
            DatumKind::Bytevector(items) => {
                formatter.write_str("#u8(")?;
                joined(formatter, items)?;
                formatter.write_str(")")
            }
            DatumKind::Prefixed { prefix, datum } => {
                write!(formatter, "({} {datum})", prefix.form())
            }
        }
    }
}

impl fmt::Display for Number {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Real(real) => write!(formatter, "{real}"),
            Self::Rectangular(real, imaginary) => {
                if imaginary.is_negative() || !imaginary.is_finite() {
                    write!(formatter, "{real}{imaginary}i")
                } else {
                    write!(formatter, "{real}+{imaginary}i")
                }
            }
            Self::Polar(magnitude, angle) => write!(formatter, "{magnitude}@{angle}"),
        }
    }
}

impl Real {
    fn is_negative(&self) -> bool {
        match self {
            Self::Integer(integer) | Self::Rational(integer, _) => integer.is_negative(),
            Self::Float(float) => float.is_sign_negative(),
        }
    }

    fn is_finite(&self) -> bool {
        match self {
            Self::Integer(_) | Self::Rational(..) => true,
            Self::Float(float) => float.is_finite(),
        }
    }
}

impl fmt::Display for Real {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Integer(integer) => write!(formatter, "{integer}"),
            Self::Rational(numerator, denominator) => {
                write!(formatter, "{numerator}/{denominator}")
            }
            Self::Float(float) if float.is_nan() => formatter.write_str("+nan.0"),
            Self::Float(float) if float.is_infinite() && float.is_sign_negative() => {
                formatter.write_str("-inf.0")
            }
            Self::Float(float) if float.is_infinite() => formatter.write_str("+inf.0"),
            Self::Float(float) => write!(formatter, "{float:?}"),
        }
    }
}

impl Integer {
    fn is_negative(&self) -> bool {
        match self {
            Self::Small(small) => small.is_negative(),
            Self::Big(digits) => digits.starts_with('-'),
        }
    }
}

impl fmt::Display for Integer {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Small(small) => write!(formatter, "{small}"),
            Self::Big(digits) => formatter.write_str(digits),
        }
    }
}
