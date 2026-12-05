//! Call contracts through a real session kernel, and the guards that hold
//! every kernel function to them.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::{json, Value};

use pa_chez::{Activation, CellOutcome};

use super::super::chez::{write_text, written_bytes, ChezSession};
use crate::kernel::call_refusals::{register_call_refusal_handler, CallRefusal};
use crate::kernel::scheme::SchemeKernelProvisioner;
use crate::kernel::shared::{host_handler, HostRequestHandlers, HostRequestPayload};
use crate::tools::kernel_cell::{KernelExecuteOptions, KernelExecutor, KernelProvisioner};

/// The error each cell raises (`None` for a cell that ran).
async fn errors(kernel: &dyn KernelExecutor, cells: &[String]) -> Vec<Option<String>> {
    let mut errors = Vec::new();
    for cell in cells {
        let result = kernel
            .execute(
                cell,
                KernelExecuteOptions {
                    signal: None,
                    timeout_ms: None,
                    on_stream: None,
                    on_late_sent_agent_message: None,
                    tool_call_id: None,
                },
            )
            .await
            .unwrap();
        errors.push(result.error.map(|error| error.evalue));
    }
    errors
}

/// What one definition declares: how many arguments it requires, its
/// optional arguments' names, each keyword with the variable it binds,
/// whether a rest parameter takes what follows, and every symbol its body
/// names.
#[derive(Debug, Default)]
struct Definition {
    required: usize,
    optional: Vec<String>,
    keywords: Vec<(String, String)>,
    rest: bool,
    body: BTreeSet<String>,
}

/// Reads a `(define (name parameter ...) body ...)` form with the kernel's
/// reader (`prelude/read.ss`), as lines: `N name`, then `R` per required
/// parameter, `O binding`, `K keyword binding`, `V` for a rest parameter,
/// and `B symbol` per symbol of the body.
const SIGNATURE: &str = r#"
(define (%signature text)
  (string->utf8
    (call-with-string-output-port
      (lambda (port)
        (define (line . parts)
          (%chez-for-each (lambda (part) (put-string port part)) parts)
          (put-char port #\newline))
        (define (keyword datum)
          (cond
            [(%keyword-mark? datum) (%keyword-mark-name datum)]
            [(symbol? datum)
             (let* ([name (symbol->string datum)] [n (string-length name)])
               (and (> n 1) (char=? (string-ref name (- n 1)) #\:) (substring name 0 (- n 1))))]
            [else #f]))
        (define (binding datum)
          (symbol->string (if (pair? datum) (car datum) datum)))
        (let*-values ([(forms mark) (%read-source text)])
          (let* ([form (car forms)] [signature (cadr form)])
            (line "N " (symbol->string (car signature)))
            (let loop ([parameters (cdr signature)])
              (cond
                [(null? parameters) #f]
                [(symbol? parameters) (line "V")]
                [(keyword (car parameters))
                 => (lambda (name)
                      (line "K #:" name " " (binding (cadr parameters)))
                      (loop (cddr parameters)))]
                [(pair? (car parameters))
                 (line "O " (binding (car parameters)))
                 (loop (cdr parameters))]
                [else (line "R") (loop (cdr parameters))]))
            (let walk ([datum (cddr form)])
              (cond
                [(pair? datum) (walk (car datum)) (walk (cdr datum))]
                [(vector? datum) (walk (vector->list datum))]
                [(symbol? datum) (line "B " (symbol->string datum))]
                [else #f]))))))))
"#;

/// Every public function the kernel's product sources define at the top
/// level (`(define (name ...) ...)` at the start of a line in a `.scm` file
/// or in the Scheme text a `.rs` file embeds), read as the kernel reads it.
/// Test files hold doubles, not the product's surface.
fn kernel_definitions() -> BTreeMap<String, Definition> {
    let activation = Activation::enter().unwrap();
    let mut session =
        ChezSession::with_hosts(&activation, Vec::new(), &[("signature", SIGNATURE)]).unwrap();
    let mut definitions = BTreeMap::new();
    let mut stack = vec![Path::new(env!("CARGO_MANIFEST_DIR")).join("src/kernel/scheme")];
    while let Some(dir) = stack.pop() {
        for entry in std::fs::read_dir(&dir).unwrap() {
            let path = entry.unwrap().path();
            if path.is_dir() {
                stack.push(path);
                continue;
            }
            let name = path.file_name().unwrap().to_string_lossy().into_owned();
            let product = path
                .extension()
                .is_some_and(|extension| extension == "scm" || extension == "rs");
            if !product || name.ends_with("tests.rs") {
                continue;
            }
            let text = std::fs::read_to_string(&path).unwrap();
            let source = text
                .split_once("#[cfg(test)]\nmod tests {")
                .map_or(text.as_str(), |(product, _)| product);
            let openings = source
                .match_indices("\n(define (")
                .chain(source.match_indices("\n(define/kw ("));
            for (at, _) in openings {
                // The form's text: up to the parenthesis that closes it,
                // strings and comments skipped.
                let mut depth = 0_u32;
                let mut letters = source[at + 1..].char_indices();
                let mut end = None;
                while let (Some((offset, letter)), None) = (letters.next(), end) {
                    match letter {
                        '(' | '[' => depth += 1,
                        ')' | ']' => {
                            depth -= 1;
                            if depth == 0 {
                                end = Some(at + 1 + offset + 1);
                            }
                        }
                        '"' => {
                            while let Some((_, inside)) = letters.next() {
                                match inside {
                                    '\\' => {
                                        letters.next();
                                    }
                                    '"' => break,
                                    _ => {}
                                }
                            }
                        }
                        ';' => {
                            letters.find(|(_, comment)| *comment == '\n');
                        }
                        '\\' => {
                            letters.next();
                        }
                        _ => {}
                    }
                }
                let form =
                    &source[at + 1..end.unwrap_or_else(|| panic!("unclosed form in {name}"))];
                let mut program = String::from("(%signature ");
                write_text(form, &mut program);
                program.push(')');
                let lines = match session.run_raw(&activation, &program) {
                    CellOutcome::Value(written) => written_bytes(&written).unwrap(),
                    other => panic!("{name}: {form}: {other:?}"),
                };
                let mut function = String::new();
                let mut definition = Definition::default();
                for line in lines.lines() {
                    let (kind, rest) = line.split_once(' ').unwrap_or((line, ""));
                    match kind {
                        "N" => function = rest.to_string(),
                        "R" => definition.required += 1,
                        "O" => definition.optional.push(rest.to_string()),
                        "K" => {
                            let (keyword, binding) = rest.split_once(' ').unwrap();
                            definition
                                .keywords
                                .push((keyword.to_string(), binding.to_string()));
                        }
                        "V" => definition.rest = true,
                        "B" => {
                            definition.body.insert(rest.to_string());
                        }
                        other => panic!("{name}: {form}: {other}"),
                    }
                }
                if !function.starts_with('%') {
                    definitions.insert(function, definition);
                }
            }
        }
    }
    definitions
}

/// What Steel's own keyword binding let through: a misspelt option ran the
/// call with the default, a repeated one took the first, and the rest tools
/// dropped extra arguments. Each is refused with what to write instead, the
/// host hears of none of them, and each is counted by its class.
#[tokio::test(flavor = "multi_thread")]
async fn a_call_its_function_does_not_declare_is_refused_before_the_function_runs() {
    let received = Arc::new(Mutex::new(Vec::new()));
    let mut handlers = HostRequestHandlers::new();
    for request_type in [
        "rlm.find_models",
        "rlm.collect",
        "rlm.abort",
        "rlm.progress.note",
        "web.search",
        "agent_observe.recent",
    ] {
        let received = Arc::clone(&received);
        handlers.register(
            request_type,
            host_handler(move |payload: HostRequestPayload| {
                received.lock().unwrap().push(payload.data);
                async { Ok(json!({"models": [], "results": []})) }
            }),
        );
    }
    let (counted, mut counts) = tokio::sync::mpsc::unbounded_channel();
    register_call_refusal_handler(
        &mut handlers,
        Some(Arc::new(move |refusal| {
            let _ = counted.send(refusal);
        })),
    );
    let kernel = SchemeKernelProvisioner::new(handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let refused = [
        (
            r#"(session-info "models" query: "claude" limt: 1)"#,
            "session-info: unknown option limt:. Did you mean limit:? session-info accepts refresh: query: limit: session-id:",
            CallRefusal::UnknownOption,
        ),
        (
            r#"(job-status "worker" tial: 5)"#,
            "job-status: unknown option tial:. Did you mean tail:? job-status accepts kind: tail: diff:",
            CallRefusal::UnknownOption,
        ),
        (
            r#"(web-search "q" max-results: 3)"#,
            "web-search: unknown option max-results:. Did you mean num-results:? web-search accepts provider: num-results: recency: timeout:",
            CallRefusal::UnknownOption,
        ),
        (
            "(end-turn force: #t)",
            "end-turn: unknown option force:. end-turn takes no options: (end-turn)",
            CallRefusal::UnknownOption,
        ),
        (
            r#"(bash "true" timout-ms: 5000)"#,
            "bash: unknown option timout-ms:. Did you mean timeout-ms:? bash accepts timeout-ms: wait-ms: background: persistent: elevated: allow-destructive:",
            CallRefusal::UnknownOption,
        ),
        (
            "(fs-find max-result: 1)",
            "fs-find: unknown option max-result:. Did you mean max-results:? fs-find accepts path: glob: name: kind: ignore-case: max-depth: hidden: gitignore: max-results:",
            CallRefusal::UnknownOption,
        ),
        (
            r#"(bash "true" '((timout-ms . 5000)))"#,
            "bash: unknown option 'timout-ms. Did you mean 'timeout-ms? bash accepts 'timeout-ms 'wait-ms 'background 'persistent 'elevated 'allow-destructive",
            CallRefusal::UnknownOption,
        ),
        (
            "(fs-find '((max-result . 1)))",
            "fs-find: unknown option 'max-result. Did you mean 'max-results? fs-find accepts 'path 'glob 'name 'kind 'ignore-case 'max-depth 'hidden 'gitignore 'max-results",
            CallRefusal::UnknownOption,
        ),
        (
            r#"(job-list "worker" kind: "agents" recent: #t limit: 1 limit: 2)"#,
            "job-list: option limit: is given twice: pass it once",
            CallRefusal::RepeatedOption,
        ),
        (
            r#"(session-info "models" query: "claude" limit:)"#,
            "session-info: option limit: has no value: write limit: followed by its value",
            CallRefusal::OptionWithoutValue,
        ),
        (
            r#"(job-cancel "worker" "other")"#,
            "job-cancel: expected 1 argument before any options, got 2: (job-cancel handle kind: signal: grace-ms: delete: force:)",
            CallRefusal::Arity,
        ),
        (
            r#"(job-wait "worker" 5 "other" kind: "child")"#,
            "job-wait: expected 0 to 2 arguments before any options, got 3: (job-wait [handle] [seconds] kind: timeout-ms: sender: sender-role: until: every: label:)",
            CallRefusal::Arity,
        ),
        (
            "(job-wait 'worker 5)",
            "job-wait: the symbol 'worker cannot be passed in a call that gives an optional argument (it would be dropped): pass a string: (job-wait [handle] [seconds] kind: timeout-ms: sender: sender-role: until: every: label:)",
            CallRefusal::Arity,
        ),
        (
            r#"(bash "true" '() 5000)"#,
            "bash: expected 1 to 2 arguments before any options, got 3: (bash command timeout-ms: wait-ms: background: persistent: elevated: allow-destructive:)",
            CallRefusal::Arity,
        ),
    ];
    let cells: Vec<String> = refused
        .iter()
        .map(|(cell, _, _)| (*cell).to_string())
        .collect();
    let raised = errors(kernel.as_ref(), &cells).await;
    let mut classes = Vec::new();
    for _ in &refused {
        classes.push(
            tokio::time::timeout(Duration::from_secs(10), counts.recv())
                .await
                .expect("every refusal is counted"),
        );
    }
    // Counts are sent without being waited for: they arrive in any order.
    let mut expected: Vec<Option<CallRefusal>> =
        refused.iter().map(|(_, _, class)| Some(*class)).collect();
    classes.sort_by_key(|class| class.map(CallRefusal::class));
    expected.sort_by_key(|class| class.map(CallRefusal::class));
    assert_eq!(
        (raised, classes, received.lock().unwrap().clone()),
        (
            refused
                .iter()
                .map(|(_, reason, _)| Some(format!("Exception in {reason}")))
                .collect(),
            expected,
            Vec::<Value>::new(),
        )
    );
}

/// Every function the kernel's sources define refuses a keyword it does not
/// declare, and each tool that takes an options hash refuses a key it does
/// not read: a function added outside [`super::load`], or a hash tool that
/// stops checking its keys, fails here. The exempt functions take a rest
/// list, which a contract cannot speak for.
#[tokio::test(flavor = "multi_thread")]
async fn every_kernel_function_refuses_an_option_it_does_not_declare() {
    let definitions = kernel_definitions();
    let mut variadic = Vec::new();
    let mut probes = Vec::new();
    for (name, definition) in &definitions {
        if definition.rest {
            variadic.push(name.as_str());
            continue;
        }
        let arguments = " \"x\"".repeat(definition.required);
        probes.push((
            format!("({name}{arguments} no-such-option: 1)"),
            format!("Exception in {name}: unknown option no-such-option:."),
        ));
        if definition
            .optional
            .iter()
            .any(|optional| optional == "options")
        {
            probes.push((
                format!("({name}{arguments} '((no-such-option . 1)))"),
                format!("Exception in {name}: unknown option 'no-such-option."),
            ));
        }
    }
    let kernel = SchemeKernelProvisioner::new(HostRequestHandlers::new(), "/")
        .ensure(None, None)
        .await
        .unwrap();
    let cells: Vec<String> = probes.iter().map(|(cell, _)| cell.clone()).collect();
    let not_refused: Vec<(String, Option<String>)> = errors(kernel.as_ref(), &cells)
        .await
        .into_iter()
        .zip(probes)
        .filter(|(raised, (_, refusal))| {
            !raised
                .as_ref()
                .is_some_and(|raised| raised.starts_with(refusal))
        })
        .map(|(raised, (cell, _))| (cell, raised))
        .collect();
    assert_eq!(
        (not_refused, variadic),
        // Any number of image paths, of values to print, and a deprecated
        // alias's keys and values.
        (
            Vec::new(),
            vec!["attach-image", "displayln", "hash", "to-string"]
        )
    );
}

/// The accepted options cannot drift from the ones read. A keyword function
/// accepts what its definition binds, so the guard is that every bound
/// keyword is used by the body. `bash` and its job functions read their
/// options from a hash in Rust: the names their table accepts are the names
/// the code reads.
#[test]
fn every_declared_option_is_read_by_its_function() {
    let unread: Vec<String> = kernel_definitions()
        .iter()
        .flat_map(|(name, definition)| {
            definition
                .keywords
                .iter()
                .filter(|(_, binding)| !definition.body.contains(binding))
                .map(|(keyword, _)| format!("{name} {keyword}"))
                .collect::<Vec<_>>()
        })
        .collect();
    let bash = include_str!("../native/bash.rs");
    let table = bash
        .split_once("let accepted: &[&str] = match operation {")
        .and_then(|(_, rest)| rest.split_once("};"))
        .map(|(table, _)| table)
        .expect("bash.rs declares its accepted options");
    let quoted_after = |text: &str, opening: &str| -> BTreeSet<String> {
        text.match_indices(opening)
            .filter_map(|(at, _)| text[at + opening.len()..].split('"').next())
            .map(str::to_string)
            .collect()
    };
    let declared: BTreeSet<String> = table
        .match_indices("&[")
        .flat_map(|(at, _)| {
            let list = table[at..].split(']').next().unwrap_or_default();
            quoted_after(list, "\"")
                .into_iter()
                .filter(|name| !name.trim_matches([',', ' ', '\n']).is_empty())
        })
        .collect();
    let mut read = quoted_after(bash, "fields.get(\"");
    read.extend(quoted_after(bash, "flag(\""));
    // The command is the function's argument, not an option.
    read.remove("command");
    assert_eq!((unread, read), (Vec::<String>::new(), declared));
}
