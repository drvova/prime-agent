//! The reader against Steel's own (`Parser::new_flat`, which builds lists
//! without lowering them), on the same text: the same datums, with the same
//! spans, or the same error at the same place.

use std::fmt::Write;

use steel::parser::ast::ExprKind;
use steel::parser::parser::Parser;
use steel::parser::tokens::TokenType;

use super::datum::{Datum, DatumKind, Span};
use super::read;

/// A datum as text, each atom and list with its span. An abbreviation, and
/// the doc form Steel's parser wraps a documented form in, have no text of
/// their own: they are written without spans.
fn ours(datum: &Datum, out: &mut String) {
    let Span { start, end } = datum.span;
    let items = |items: &[Datum], out: &mut String| {
        for (at, item) in items.iter().enumerate() {
            if at > 0 {
                out.push(' ');
            }
            ours(item, out);
        }
    };
    match &datum.kind {
        DatumKind::List {
            items: list, tail, ..
        } if list.first().and_then(Datum::symbol) == Some("@doc") => {
            let _ = write!(out, "(@doc {}", list[1]);
            for item in &list[2..] {
                match item.symbol() {
                    Some(name) if list.len() == 4 => {
                        let _ = write!(out, " {name}");
                    }
                    _ => {
                        out.push(' ');
                        ours(item, out);
                    }
                }
            }
            assert!(tail.is_none());
            out.push(')');
        }
        DatumKind::List {
            items: list, tail, ..
        } => {
            out.push('(');
            items(list, out);
            if let Some(tail) = tail {
                out.push_str(" . ");
                ours(tail, out);
            }
            let _ = write!(out, ")@{start}..{end}");
        }
        DatumKind::Vector(list) => {
            out.push_str("#(");
            items(list, out);
            let _ = write!(out, ")@{start}..{end}");
        }
        DatumKind::Bytevector(list) => {
            out.push_str("#u8(");
            items(list, out);
            let _ = write!(out, ")@{start}..{end}");
        }
        DatumKind::Prefixed { prefix, datum } => {
            let _ = write!(out, "({} ", prefix.form());
            ours(datum, out);
            out.push(')');
        }
        DatumKind::Symbol(name) => {
            let _ = write!(out, "{name}@{start}..{end}");
        }
        DatumKind::Syntax(word) => {
            let _ = write!(out, "<{}>@{start}..{end}", word.name());
        }
        DatumKind::Keyword(_)
        | DatumKind::String(_)
        | DatumKind::Character(_)
        | DatumKind::Boolean(_)
        | DatumKind::Number(_) => {
            let _ = write!(out, "{datum}@{start}..{end}");
        }
    }
}

/// Steel's parsed form in the same text.
fn steels(expression: &ExprKind, out: &mut String) {
    let items = |items: &[ExprKind], out: &mut String| {
        for (at, item) in items.iter().enumerate() {
            if at > 0 {
                out.push(' ');
            }
            steels(item, out);
        }
    };
    // The heads Steel's parser writes for an unquote outside a quasiquote.
    let unraw = |name: &str| {
        name.strip_prefix("#%")
            .filter(|bare| bare.starts_with("unquote"))
            .unwrap_or(name)
            .to_string()
    };
    match expression {
        ExprKind::Atom(atom) => {
            let span = atom.syn.span;
            let text = match &atom.syn.ty {
                TokenType::Identifier(name) => unraw(name.resolve()),
                TokenType::StringLiteral(text) => format!("\"{}\"", text.resolve()),
                TokenType::Keyword(_)
                | TokenType::CharacterLiteral(_)
                | TokenType::BooleanLiteral(_)
                | TokenType::Number(_) => atom.syn.ty.to_string(),
                other => format!("<{other}>"),
            };
            out.push_str(&text);
            // The atoms of a form the parser makes up have no text.
            if span.end > 0 {
                let _ = write!(out, "@{}..{}", span.start, span.end);
            }
        }
        ExprKind::Quote(quote) => {
            out.push_str("(quote ");
            steels(&quote.expr, out);
            out.push(')');
        }
        ExprKind::List(list) if list.location.end == 0 => {
            // An abbreviation's form, or a doc form: written as `ours`
            // writes them.
            let head = match list.first() {
                Some(ExprKind::Atom(atom)) => match &atom.syn.ty {
                    TokenType::Identifier(name) => unraw(name.resolve()),
                    other => other.to_string(),
                },
                _ => String::new(),
            };
            let _ = write!(out, "({head}");
            for item in &list[1..] {
                out.push(' ');
                match item {
                    ExprKind::Atom(atom) if atom.syn.span.end == 0 => {
                        let _ = write!(out, "{}", atom.syn.ty);
                    }
                    other => steels(other, out),
                }
            }
            out.push(')');
        }
        ExprKind::List(list) => {
            out.push('(');
            match list.split_improper() {
                Some((items_before, tail)) => {
                    items(items_before, out);
                    out.push_str(" . ");
                    steels(tail, out);
                }
                None => items(list, out),
            }
            let _ = write!(out, ")@{}..{}", list.location.start, list.location.end);
        }
        ExprKind::Vector(vector) => {
            out.push_str(if vector.bytes { "#u8(" } else { "#(" });
            items(&vector.args, out);
            let _ = write!(out, ")@{}..{}", vector.span.start, vector.span.end);
        }
        other => panic!("a flat parse made {other:?}"),
    }
}

/// What each reader makes of `source`: its datums, or its error.
fn both(source: &str) -> (String, String) {
    let mut reader = String::new();
    match read(source) {
        Ok(datums) => {
            for datum in &datums {
                ours(datum, &mut reader);
                reader.push('\n');
            }
        }
        Err(error) => {
            let _ = write!(
                reader,
                "error: {error} @{}..{}",
                error.span.start, error.span.end
            );
        }
    }
    let mut steel = String::new();
    match Parser::new_flat(source, None).collect::<Result<Vec<_>, _>>() {
        Ok(expressions) => {
            for expression in &expressions {
                steels(expression, &mut steel);
                steel.push('\n');
            }
        }
        Err(error) => {
            let span = error.span();
            let _ = write!(steel, "error: {error} @{}..{}", span.start, span.end);
        }
    }
    (reader, steel)
}

/// Every token class and structure Steel's reader takes, the quirks it
/// reads a source with, and the errors it raises.
#[test]
fn the_reader_reads_what_steels_reader_reads() {
    let accepted = [
        // Lists, brackets, dots, vectors.
        "(a b c) [a (b) {c}] () (a . b) (a b . (c d)) #(1 2 3) #u8(0 255) #()",
        // Strings: every escape, a newline in the literal, line continuations.
        r#""plain" "e \n\t\\ \" \a\b\0\r\|" "hex \x41; \u{1F600} \u42;" "x\x3bb;""#,
        "\"multi\nline\" \"cont \\\n    inued\" \"sp \\   \n   x\" \"tab\\\t\n\tz\"",
        "#<<END\nline one\nline two END after",
        // Characters.
        r"#\a #\space #\newline #\x41 #\u{3bb} #\SPACE #\( #\) #\[ #\λ #\x #\u #\tab #\Null #\x+41",
        "(#\\( a) [#\\] b]",
        // Numbers.
        "1 -2 +3 1.5 .5 -.5 1e10 1E-3 1/2 -3/4 #x1F #XfF #b101 #o17 #d99 #b102",
        "12345678901234567890123 -99999999999999999999 #xFFFFFFFFFFFFFFFFFF +inf.0 -inf.0 +nan.0",
        "1+2i -i +i 1@2 1.5e-3 1/2+3/4i 1e5+2e-3i 1+ 1-2-3 #define",
        // Booleans and keywords.
        "#t #f #true #false #T #:key #:a-b #:x{ #:",
        // Identifiers, escaped ones, and the words Steel reads as syntax.
        r"|hello world| |a\x41;b| || |a\|b| a\ b λ ->x a->b set! define defn fn #%plain-lambda",
        "%plain-let return! begin lambda quote syntax-rules define-syntax require if let #%define ... . .x a.b",
        // The quirks: a word after `+`, a number before a delimiter, `#` words.
        "+x +foo +- (f +define) 1;c\n2\"s\" 3'x 4`y 5,z {6} #t;x #f\"s\" #hash(a 1) #e1.5 #<foo # (a) #",
        // Abbreviations, long forms and their contexts.
        "'a `(a ,b ,@c) '(quote x) #'a #`(a #,b #,@c) ''a ',a `,`,a",
        "(quasiquote (a (unquote b) (unquote-splicing c))) (unquote x) ,x ,@y (quote (a b))",
        "(a 'b `c ,d ,@e #'f) (a . 'b) (a . `(b ,c)) (a . ,b) (a . #,b) (a . #(1))",
        // (A tail Steel lowers, `(a . (if x y z))`, is not joined; the flat
        // parse lowers nothing, so it is not compared here.)
        "(a . (b . c)) '(a . (if x y z)) (a . (f x)) (a b . ())",
        // Comments and datum comments.
        "; line\n(a ; inner\n b) #| block #| nested |# |# c #;(skip me) d (e #;f g) #;#;h i j '#;k l",
        "(a #;b . c) (a . #;b c) #;'x y '#;#;a b c #;#|c|# d",
        // Doc comments.
        ";;@doc\n;; first\n;;second\n(define (f) 1)\n(g)",
        ";;@doc\n;; m\n(define-syntax m (syntax-rules () [(_ x) x]))\n(after)",
        ";;@doc\n(define (v x) x)\n;; later\n(define (w x) x)",
        ";;@doc\n;; one\n;;@doc\n;; two\n#|c|#\n(f)",
        "(quasiquote top)\n;;@doc\n;; dropped\n(define (h) 1)",
        "'#;a ;;@doc\n;; inside\n b",
        // A shebang line.
        "#!/usr/bin/env steel\n(a)",
        "",
        "  ; only a comment\n",
        // The kernel's own Scheme files.
        include_str!("../host_api/agents.scm"),
        include_str!("../host_api/bridge.scm"),
        include_str!("../host_api/events.scm"),
        include_str!("../host_api/harness.scm"),
        include_str!("../host_api/hypothesis.scm"),
        include_str!("../host_api/interaction.scm"),
        include_str!("../host_api/rlm.scm"),
        include_str!("../host_api/session.scm"),
        include_str!("../host_api/web.scm"),
        include_str!("../host_api/worktree.scm"),
        include_str!("../factory/api.scm"),
        include_str!("../factory/bridge.scm"),
        include_str!("../jobs/api.scm"),
        include_str!("../jobs/deprecated.scm"),
        include_str!("../mcp/api.scm"),
        include_str!("../rizin/api.scm"),
    ];
    let refused = [
        "\"unterminated",
        "\"bad \\q\"",
        "\"\\x41\"",
        "\"\\x;\"",
        "\"\\xD800;\"",
        "\"\\ x\"",
        "(a b",
        "(a (b c) 'd",
        "(a b]",
        "#(1 2]",
        ")",
        "(a))",
        "#\\",
        "#\\abc",
        "#\\nul",
        "#\\xZZ",
        "#\\u{41",
        "##",
        "#| open",
        "#<<END\nnever closed",
        "#<< bad",
        "(. a)",
        "(a . b c)",
        "(a .)",
        "(a . . b)",
        "(a #; . b)",
        "#(1 . 2)",
        "#u8(1 . 2)",
        "#u8(256)",
        "#u8(a)",
        "#u8(#;x 1)",
        "(a #;)",
        "#;",
        "'#;",
        "'",
        "(a '",
        "(a ')",
        "'(a b",
        "1/0",
        "#x1/0",
        "|unterminated",
        "|a\\q|",
    ];
    let (reader, steel): (Vec<_>, Vec<_>) = accepted
        .iter()
        .chain(&refused)
        .map(|source| {
            let (reader, steel) = both(source);
            ((*source, reader), (*source, steel))
        })
        .unzip();
    assert_eq!(reader, steel);
    // The accepted ones read, the refused ones do not.
    let errors: Vec<bool> = accepted
        .iter()
        .chain(&refused)
        .map(|source| read(source).is_err())
        .collect();
    let expected: Vec<bool> = accepted
        .iter()
        .map(|_| false)
        .chain(refused.iter().map(|_| true))
        .collect();
    assert_eq!(errors, expected);
}

/// Nesting runs on the reader's own stack, reading and dropping alike:
/// deeper than a test thread's stack holds were either to recurse.
#[test]
fn nesting_does_not_run_off_the_stack() {
    let levels = 200_000;
    let lists = format!("{}x{}", "(".repeat(levels), ")".repeat(levels));
    let quotes = format!("{}x", "'".repeat(levels));
    let counts: Vec<usize> = [lists, quotes]
        .iter()
        .map(|source| read(source).map(|datums| datums.len()).unwrap())
        .collect();
    assert_eq!(counts, vec![1, 1]);
}

#[test]
fn a_span_gives_its_line_and_column() {
    let source = "(a\n  λb\n c)";
    let spans: Vec<(usize, usize)> = [0, 5, 10]
        .into_iter()
        .map(|start| Span::new(start, start + 1).line_column(source))
        .collect();
    assert_eq!(spans, vec![(1, 1), (2, 3), (3, 2)]);
}
