//! Steel's tokens, read as `steel-parser` 0.8.3's lexer reads them. Its
//! quirks are kept, since they decide what a source means: a word that
//! starts with `+` is read as `+` and the rest (`+x` is two identifiers,
//! both spanning the whole word), a number followed directly by `;`, `"`,
//! `'`, `` ` ``, `,`, `{` or `}` is a symbol (`1;` is the identifier `1`),
//! and a `#` word reads up to whitespace, a bracket or a quote, so `#t;x`
//! is one identifier.

use std::fmt;
use std::iter::Peekable;
use std::num::ParseIntError;
use std::str::Chars;

use super::datum::{DatumKind, Prefix, Span, SyntaxWord};
use super::{ReadError, ReadErrorKind};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Paren {
    Round,
    Square,
    Curly,
}

impl Paren {
    pub(super) fn close(self) -> char {
        match self {
            Self::Round => ')',
            Self::Square => ']',
            Self::Curly => '}',
        }
    }
}

/// What an opening bracket opens besides a list.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Modifier {
    /// `#(`
    Vector,
    /// `#u8(`
    Bytes,
}

#[derive(Debug, Clone, PartialEq)]
pub(super) enum TokenKind {
    Open(Paren, Option<Modifier>),
    Close(Paren),
    Prefix(Prefix),
    /// A token that is a datum by itself.
    Atom(DatumKind),
    /// `; ...` to the end of the line, or `#| ... |#`.
    Comment,
    /// `#;`
    DatumComment,
}

#[derive(Debug, Clone, PartialEq)]
pub(super) struct Token {
    pub(super) kind: TokenKind,
    pub(super) span: Span,
}

/// Why a token could not be read: Steel's `TokenError`, with its wording.
#[derive(Debug, Clone, PartialEq)]
pub(super) enum LexFailure {
    UnexpectedChar(char),
    IncompleteString,
    IncompleteIdentifier,
    IncompleteComment,
    InvalidWhitespace,
    InvalidStringEscape(char),
    InvalidCharacter,
    ZeroDenominator,
    UnclosedHexEscape(char),
    InvalidCharName,
    InvalidHexEscapeLiteral(ParseIntError),
    InvalidHexCodePoint(u32),
}

impl fmt::Display for LexFailure {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::UnexpectedChar(letter) => write!(formatter, "unexpected char {letter:?}"),
            Self::IncompleteString => formatter.write_str("incomplete string"),
            Self::IncompleteIdentifier => formatter.write_str("incomplete identifier"),
            Self::IncompleteComment => formatter.write_str("incomplete comment"),
            Self::InvalidWhitespace => {
                formatter.write_str("unexpected character, expected whitespace or newline")
            }
            Self::InvalidStringEscape(letter) => write!(formatter, "invalid escape {letter:?}"),
            Self::InvalidCharacter => formatter.write_str("invalid character"),
            Self::ZeroDenominator => {
                formatter.write_str("division by zero is not allowed in rational literals")
            }
            Self::UnclosedHexEscape(close) => {
                write!(formatter, "unclosed hex escape, expected {close:?}")
            }
            Self::InvalidCharName => formatter.write_str("invalid character name"),
            Self::InvalidHexEscapeLiteral(error) => {
                write!(formatter, "invalid hex escape literal, {error}")
            }
            Self::InvalidHexCodePoint(code) => write!(formatter, "invalid code point {code:x}"),
        }
    }
}

type Lexed<T> = Result<T, LexFailure>;

pub(super) struct Lexer<'a> {
    source: &'a str,
    chars: Peekable<Chars<'a>>,
    /// The second half of a word that starts with `+`.
    queued: Option<TokenKind>,
    start: usize,
    end: usize,
    /// Where a failure is, when it is not the whole token.
    error: Option<Span>,
}

impl<'a> Lexer<'a> {
    pub(super) fn new(source: &'a str) -> Self {
        let mut lexer = Self {
            source,
            chars: source.chars().peekable(),
            queued: None,
            start: 0,
            end: 0,
            error: None,
        };
        // A `#!` first line is skipped (its newline is whitespace).
        if source.starts_with("#!") {
            let shebang = source.split('\n').next().unwrap_or_default();
            lexer.start = shebang.len();
            lexer.end = shebang.len();
            for _ in shebang.chars() {
                lexer.chars.next();
            }
        }
        lexer
    }

    /// The current token's text.
    pub(super) fn slice(&self) -> &'a str {
        &self.source[self.start..self.end]
    }

    fn eat(&mut self) -> Option<char> {
        let letter = self.chars.next()?;
        self.end += letter.len_utf8();
        Some(letter)
    }

    fn peek(&mut self) -> Option<char> {
        self.chars.peek().copied()
    }

    fn token(&mut self) -> Option<Lexed<TokenKind>> {
        if let Some(queued) = self.queued.take() {
            return Some(Ok(queued));
        }
        while let Some(letter) = self.peek() {
            if !letter.is_whitespace() {
                break;
            }
            self.eat();
        }
        self.start = self.end;
        let token = match self.peek()? {
            ';' => {
                self.eat();
                self.rest_of_line();
                Ok(TokenKind::Comment)
            }
            '"' => self.string(),
            open @ ('(' | '[' | '{') => {
                self.eat();
                let paren = match open {
                    '[' => Paren::Square,
                    '{' => Paren::Curly,
                    _ => Paren::Round,
                };
                Ok(TokenKind::Open(paren, None))
            }
            close @ (')' | ']' | '}') => {
                self.eat();
                let paren = match close {
                    ']' => Paren::Square,
                    '}' => Paren::Curly,
                    _ => Paren::Round,
                };
                Ok(TokenKind::Close(paren))
            }
            '\'' => {
                self.eat();
                Ok(TokenKind::Prefix(Prefix::Quote))
            }
            '`' => {
                self.eat();
                Ok(TokenKind::Prefix(Prefix::Quasiquote))
            }
            ',' => {
                self.eat();
                if self.peek() == Some('@') {
                    self.eat();
                    Ok(TokenKind::Prefix(Prefix::UnquoteSplicing))
                } else {
                    Ok(TokenKind::Prefix(Prefix::Unquote))
                }
            }
            '+' | '-' | '.' => {
                self.eat();
                self.number()
            }
            '#' => {
                self.eat();
                match self.peek() {
                    Some('x' | 'X' | 'd' | 'D' | 'o' | 'O' | 'b' | 'B') => {
                        self.eat();
                        self.number()
                    }
                    Some('|') => self.nestable_comment(),
                    Some(';') => {
                        self.eat();
                        Ok(TokenKind::DatumComment)
                    }
                    Some('#') => {
                        self.eat();
                        Err(LexFailure::UnexpectedChar('#'))
                    }
                    Some('<') => {
                        self.eat();
                        if self.peek() == Some('<') {
                            self.eat();
                            self.here_string()
                        } else {
                            self.word()
                        }
                    }
                    _ => self.hash_value(),
                }
            }
            digit if digit.is_ascii_digit() => self.number(),
            _ => self.word(),
        };
        Some(token)
    }

    fn rest_of_line(&mut self) {
        while let Some(letter) = self.eat() {
            if letter == '\n' {
                break;
            }
        }
    }

    /// `#<<END` then a line, up to the next `END`.
    fn here_string(&mut self) -> Lexed<TokenKind> {
        let mut delimiter = String::new();
        while let Some(letter) = self.eat() {
            match letter {
                '\n' => break,
                '\r' => {}
                space if space.is_whitespace() => return Err(LexFailure::UnexpectedChar(space)),
                other => delimiter.push(other),
            }
        }
        let mut text = String::new();
        while let Some(letter) = self.eat() {
            text.push(letter);
            if text.ends_with(&delimiter) {
                text.truncate(text.len() - delimiter.len());
                return Ok(TokenKind::Atom(DatumKind::String(text)));
            }
        }
        Err(LexFailure::IncompleteString)
    }

    fn string(&mut self) -> Lexed<TokenKind> {
        self.eat();
        let mut text = String::new();
        while let Some(letter) = self.eat() {
            match letter {
                '"' => return Ok(TokenKind::Atom(DatumKind::String(text))),
                '\\' => {
                    if let Some(escaped) = self.escape(LexFailure::IncompleteString, '"')? {
                        text.push(escaped);
                    }
                }
                other => text.push(other),
            }
        }
        Err(LexFailure::IncompleteString)
    }

    /// The character an escape after `\` stands for; `None` for a line
    /// continuation (`\` then spaces, a newline and the next line's
    /// indentation).
    fn escape(&mut self, incomplete: LexFailure, delimiter: char) -> Lexed<Option<char>> {
        let simple = match self.peek() {
            None => return Err(incomplete),
            Some('"') => '"',
            Some('a') => '\x07',
            Some('b') => '\x08',
            Some('\\') => '\\',
            Some('|') => '|',
            Some('t') => '\t',
            Some('n') => '\n',
            Some('r') => '\r',
            Some('0') => '\0',
            Some(code @ ('x' | 'u')) => {
                self.eat();
                let start = self.end - 2;
                let close = if code == 'u' && self.peek() == Some('{') {
                    self.eat();
                    '}'
                } else {
                    ';'
                };
                let mut digits = String::new();
                let closed = loop {
                    let Some(letter) = self.eat() else {
                        return Err(incomplete);
                    };
                    match letter {
                        letter if letter == close => break true,
                        ';' | '\\' | '\n' | '(' | ')' | '[' | ']' | '{' | '}' => break false,
                        letter if letter == delimiter => break false,
                        letter => digits.push(letter),
                    }
                };
                if !closed {
                    self.error = Some(Span::new(start, self.end - 1));
                    return Err(LexFailure::UnclosedHexEscape(close));
                }
                let span = Span::new(start, self.end);
                let code = u32::from_str_radix(&digits, 16).map_err(|error| {
                    self.error = Some(span);
                    LexFailure::InvalidHexEscapeLiteral(error)
                })?;
                return char::from_u32(code).map(Some).ok_or_else(|| {
                    self.error = Some(span);
                    LexFailure::InvalidHexCodePoint(code)
                });
            }
            Some(first @ (' ' | '\t' | '\n')) => {
                self.eat();
                let mut trimming = first == '\n';
                loop {
                    match self.peek() {
                        None => return Err(incomplete),
                        Some(' ' | '\t') => {
                            self.eat();
                        }
                        Some('\n') if !trimming => {
                            self.eat();
                            trimming = true;
                        }
                        Some(_) if trimming => return Ok(None),
                        Some(other) => {
                            self.error = Some(Span::new(self.end, self.end + other.len_utf8()));
                            return Err(LexFailure::InvalidWhitespace);
                        }
                    }
                }
            }
            Some(other) => {
                self.error = Some(Span::new(self.end - 1, self.end + other.len_utf8()));
                return Err(LexFailure::InvalidStringEscape(other));
            }
        };
        self.eat();
        Ok(Some(simple))
    }

    /// A word after `#`: a boolean, a syntax quote, a keyword, a character,
    /// the opening of a vector or bytevector, or else an identifier.
    fn hash_value(&mut self) -> Lexed<TokenKind> {
        while let Some(letter) = self.peek() {
            match letter {
                '\\' => {
                    self.eat();
                    self.eat();
                }
                '\'' | '`' => {
                    self.eat();
                    break;
                }
                ',' => {
                    self.eat();
                    if self.peek() == Some('@') {
                        self.eat();
                    }
                    break;
                }
                '(' | '[' | ')' | ']' => break,
                space if space.is_whitespace() => break,
                _ => {
                    self.eat();
                }
            }
        }
        match self.slice() {
            "#true" | "#t" => Ok(TokenKind::Atom(DatumKind::Boolean(true))),
            "#false" | "#f" => Ok(TokenKind::Atom(DatumKind::Boolean(false))),
            "#'" => Ok(TokenKind::Prefix(Prefix::Syntax)),
            "#`" => Ok(TokenKind::Prefix(Prefix::Quasisyntax)),
            "#," => Ok(TokenKind::Prefix(Prefix::Unsyntax)),
            "#,@" => Ok(TokenKind::Prefix(Prefix::UnsyntaxSplicing)),
            keyword if keyword.starts_with("#:") => {
                Ok(TokenKind::Atom(DatumKind::Keyword(keyword.to_string())))
            }
            character if character.starts_with("#\\") => {
                if character.len() <= 2 {
                    return Err(LexFailure::InvalidCharacter);
                }
                character_named(&character[2..])
                    .map(|character| TokenKind::Atom(DatumKind::Character(character)))
                    .inspect_err(|_| self.error = Some(Span::new(self.start, self.end)))
            }
            "#" if self.peek() == Some('(') => {
                self.eat();
                Ok(TokenKind::Open(Paren::Round, Some(Modifier::Vector)))
            }
            "#u8" if self.peek() == Some('(') => {
                self.eat();
                Ok(TokenKind::Open(Paren::Round, Some(Modifier::Bytes)))
            }
            _ => self.word(),
        }
    }

    fn number(&mut self) -> Lexed<TokenKind> {
        while let Some(letter) = self.peek() {
            match letter {
                '0'..='9'
                | '+'
                | '-'
                | '.'
                | '/'
                | '@'
                | 'a'
                | 'A'
                | 'b'
                | 'B'
                | 'c'
                | 'C'
                | 'd'
                | 'D'
                | 'e'
                | 'E'
                | 'f'
                | 'F'
                | 'i'
                | 'n' => {
                    self.eat();
                }
                '(' | ')' | '[' | ']' => break,
                space if space.is_whitespace() => break,
                _ => return self.word(),
            }
        }
        match super::number::parse(self.slice())? {
            Some(number) => Ok(TokenKind::Atom(DatumKind::Number(number))),
            None => self.word(),
        }
    }

    /// The rest of an identifier (or a word Steel reads as syntax), whose
    /// start may already be eaten; `|...|` when it starts with `|`.
    fn word(&mut self) -> Lexed<TokenKind> {
        let escaped = self.peek() == Some('|');
        if escaped {
            self.eat();
        }
        // The identifier with its escapes decoded, when one is escaped.
        let mut decoded = String::new();
        while let Some(letter) = self.peek() {
            match letter {
                '|' if escaped => {
                    self.eat();
                    break;
                }
                '\\' if escaped => {
                    self.eat();
                    if let Some(letter) = self.escape(LexFailure::IncompleteIdentifier, '|')? {
                        decoded.push(letter);
                    }
                }
                letter if escaped => {
                    decoded.push(letter);
                    self.eat();
                }
                '(' | '[' | ')' | ']' | '{' | '}' | '\'' | '"' | '`' | ';' | ',' => break,
                space if space.is_whitespace() => break,
                '\\' => {
                    self.eat();
                    self.eat();
                }
                _ => {
                    self.eat();
                }
            }
        }
        let word = self.slice();
        let syntax = match word {
            "." => SyntaxWord::Dot,
            "if" => SyntaxWord::If,
            "let" => SyntaxWord::Let,
            "define" | "defn" | "#%define" => SyntaxWord::Define,
            "%plain-let" => SyntaxWord::PlainLet,
            "return!" => SyntaxWord::Return,
            "begin" => SyntaxWord::Begin,
            "lambda" | "fn" | "#%plain-lambda" | "λ" => SyntaxWord::Lambda,
            "quote" => SyntaxWord::Quote,
            "syntax-rules" => SyntaxWord::SyntaxRules,
            "define-syntax" => SyntaxWord::DefineSyntax,
            "..." => SyntaxWord::Ellipsis,
            "set!" => SyntaxWord::Set,
            "require" => SyntaxWord::Require,
            _ => {
                return match word.as_bytes() {
                    [b'+', _, ..] => {
                        self.queued =
                            Some(TokenKind::Atom(DatumKind::Symbol(word[1..].to_string())));
                        Ok(TokenKind::Atom(DatumKind::Symbol("+".to_string())))
                    }
                    [b'|', .., b'|'] if escaped => {
                        Ok(TokenKind::Atom(DatumKind::Symbol(if decoded.is_empty() {
                            word[1..word.len() - 1].to_string()
                        } else {
                            decoded
                        })))
                    }
                    _ if escaped => Err(LexFailure::IncompleteIdentifier),
                    _ => Ok(TokenKind::Atom(DatumKind::Symbol(word.to_string()))),
                };
            }
        };
        Ok(TokenKind::Atom(DatumKind::Syntax(syntax)))
    }

    /// `#| ... |#`, nesting.
    fn nestable_comment(&mut self) -> Lexed<TokenKind> {
        self.eat();
        let mut depth = 1;
        while let Some(letter) = self.eat() {
            match letter {
                '|' if self.peek() == Some('#') => {
                    self.eat();
                    depth -= 1;
                    if depth == 0 {
                        return Ok(TokenKind::Comment);
                    }
                }
                '#' if self.peek() == Some('|') => {
                    self.eat();
                    depth += 1;
                }
                _ => {}
            }
        }
        Err(LexFailure::IncompleteComment)
    }
}

/// The character `#\name` names.
fn character_named(name: &str) -> Lexed<char> {
    const NAMED: [(&str, char); 9] = [
        ("alarm", '\x07'),
        ("backspace", '\x08'),
        ("delete", '\x7F'),
        ("escape", '\x1B'),
        ("newline", '\n'),
        ("null", '\0'),
        ("return", '\r'),
        ("space", ' '),
        ("tab", '\t'),
    ];
    if let Some((_, named)) = NAMED
        .iter()
        .find(|(spelled, _)| spelled.eq_ignore_ascii_case(name))
    {
        return Ok(*named);
    }
    let first = name.as_bytes()[0];
    if !((first == b'u' || first == b'x') && name.len() > 1) {
        let mut letters = name.chars();
        return match (letters.next(), letters.next()) {
            (Some(only), None) => Ok(only),
            _ => Err(LexFailure::InvalidCharName),
        };
    }
    let digits = if first == b'u' && name.as_bytes().get(1) == Some(&b'{') {
        if name.as_bytes().last() != Some(&b'}') {
            return Err(LexFailure::UnclosedHexEscape('}'));
        }
        &name[2..name.len() - 1]
    } else {
        &name[1..]
    };
    let code = u32::from_str_radix(digits, 16).map_err(LexFailure::InvalidHexEscapeLiteral)?;
    char::from_u32(code).ok_or(LexFailure::InvalidHexCodePoint(code))
}

impl Iterator for Lexer<'_> {
    type Item = Result<Token, ReadError>;

    fn next(&mut self) -> Option<Self::Item> {
        let token = self.token()?;
        let span = Span::new(self.start, self.end);
        Some(match token {
            Ok(kind) => Ok(Token { kind, span }),
            Err(failure) => {
                let span = self.error.unwrap_or(span);
                let kind = match failure {
                    LexFailure::IncompleteString
                    | LexFailure::IncompleteIdentifier
                    | LexFailure::IncompleteComment => ReadErrorKind::UnexpectedEof,
                    other => ReadErrorKind::Syntax(other.to_string()),
                };
                Err(ReadError { kind, span })
            }
        })
    }
}
