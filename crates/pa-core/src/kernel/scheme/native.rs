//! The tools a session's Scheme kernel runs itself, in this process, rather
//! than asking the session for them through `(%host-request ...)`.
//!
//! Options are keywords (`(fs-read path #:start 1 #:end 40)`); for one
//! release each tool also takes them as one hash in their place, with a
//! deprecation notice (`%tool-options`).
//!
//! - `(bash command #:timeout-ms ...)` runs a shell command in the session's working
//!   directory and returns a hash: `'exit-code`, `'output` (stdout and stderr
//!   together, in the order written), `'truncated`, `'timed-out`,
//!   `'duration-ms`, and more. A failing command is a result, not an error.
//!   Background jobs, wait windows, and the `bash-*` job functions are
//!   described in `native/bash.rs`.
//! - `(fs-read path #:start #:end)` returns a file's lines under edit anchors:
//!   `'path`, `'start`, `'end`, `'total-lines`, `'lines` (each a hash of
//!   `'line`, `'anchor`, `'text`), `'truncated`, `'line-ends`, `'encoding`,
//!   `'final-newline`, `'text`. Options: `#:start`, `#:end` (1-based, inclusive).
//! - `(fs-grep pattern #:path ...)` returns `'matches` (each a hash of `'path`,
//!   `'line`, `'column`, `'text`, `'extra-lines`, `'before`, `'after`),
//!   `'files-searched`, `'files-matched`, `'truncated`, `'unreadable`, `'text`.
//!   Options: `#:path`, `#:glob`, `#:type`, `#:case`, `#:literal`, `#:word`,
//!   `#:multiline`, `#:context`, `#:before`, `#:after`, `#:hidden`,
//!   `#:gitignore`, `#:max-results`, `#:max-per-file`, `#:max-columns`.
//! - `(fs-find #:path ...)` returns `'entries` (each a hash of `'path`,
//!   `'kind`, and for files `'size`), `'truncated`, `'text`. Options:
//!   `#:path`, `#:hidden`, `#:gitignore`, `#:max-results`, and either
//!   `#:glob` (a path glob) or `#:name`, `#:kind`, `#:ignore-case`,
//!   `#:max-depth`.
//! - `(fs-edit path edits)` applies one atomic patch of anchored edits (one
//!   hash, or a list of them): `(hash 'replace anchor 'text new)`, with
//!   `(list first last)` for a range, `(hash 'delete anchor)`,
//!   `(hash 'insert-after anchor 'text new)`, `(hash 'insert-before ...)`,
//!   `(hash 'append text)`. Returns `'applied`, `'path`, `'edits`, `'removed`,
//!   `'added`, `'total-lines`, `'hunks`, `'text`.
//! - `fs-symbol` and the rest of `fs-edit` are listed
//!   in `native/files.rs`.
//!
//! Every failure raises a Scheme error naming the tool and the reason. Paths
//! resolve against the session's working directory and print relative to it.

use std::path::PathBuf;
use std::sync::{Arc, Mutex, PoisonError};

use anyhow::anyhow;
use serde_json::Value;
use steel::gc::Gc;
use steel::rvals::SteelVal;

use super::engine::{Arity, KernelEngine, Reply, Shape};

use crate::kernel::call_policy::{CallKind, NativeFamily};
use crate::tools::tool_definition::AbortSignal;

mod bash;
mod edit_check;
mod edit_replace;
mod files;
mod harness;
mod hypothesis;
mod reuse;
#[cfg(test)]
mod tests;
mod worktree;

pub use bash::run_elevation_helper;
pub(super) use bash::BashJobs;
#[cfg(windows)]
pub(crate) use bash::JobObject;
pub(crate) use files::FileReads;
pub(super) use reuse::watch_skill_files;

/// The stop signal of the cell a session's engine is running: the kernel
/// installs each cell's signal as it starts and cancels it when the cell is
/// aborted or times out, so a host function that blocks can end on its own.
pub(super) type CellSignal = Arc<Mutex<AbortSignal>>;

/// A session tool's outcome as the JSON reply its Scheme wrapper decodes:
/// `{"value": ...}`, or `{"error": "<operation>: <reason>"}`.
fn reply_json(operation: &str, outcome: anyhow::Result<Value>) -> String {
    match outcome {
        Ok(value) => serde_json::json!({ "value": value }),
        Err(error) => serde_json::json!({ "error": format!("{operation}: {error:#}") }),
    }
    .to_string()
}

/// Define the primitives behind the worktree, harness, and hypotheses
/// functions of the host API, which is loaded after them. They answer from
/// `handlers`, work and store where `session` says, and end with the cell
/// that called them. Must be called from within a tokio runtime.
pub(super) fn register_session_tools(
    engine: &mut dyn KernelEngine,
    handlers: &crate::kernel::shared::HostRequestHandlers,
    session: &super::SessionEnvironment,
) {
    harness::register(engine, session);
    reuse::register(engine, session);
    let worktrees = Arc::new(worktree::Worktrees::new(handlers.clone(), session));
    worktree::register(engine, Arc::clone(&worktrees), &session.admission);
    hypothesis::register(engine, handlers.clone(), worktrees, &session.admission);
}

/// The Scheme side of the native tools, defined in every session engine
/// after its `%native-call` primitive is registered.
const TOOLS: &str = r#"
(define (%native operation options)
  (let ([reply (%native-call operation options)])
    (if (hash-contains? reply 'error)
        (%native-raise (hash-ref reply 'error))
        (hash-ref reply 'value))))

;; The names of an options hash's keys.
(define (%option-names options)
  (map symbol->string (filter symbol? (hash-keys->list options))))

;; The options of a call to `name`, whose positional `arguments` are written
;; as its keyword form writes them: the keywords `pairs` gives (each name,
;; then its value; one left at its default, `void`, is not given). For one
;; release a call may pass its options as one hash, `legacy`, instead: the
;; hash is the options, and the first such call of each function in a kernel
;; prints its deprecation notice. A call that passes both is refused.
(define (%tool-options name arguments legacy . pairs)
  (let loop ([rest pairs] [given (hash)])
    (cond
      [(not (null? rest))
       (loop (cddr rest)
             (if (void? (cadr rest)) given (hash-insert given (car rest) (cadr rest))))]
      [(not legacy) given]
      [(not (hash? legacy))
       (%native-raise
        (string-append name ": its options are keywords, not a positional argument: "
                       (%keyword-form name arguments (list "option"))))]
      [(> (hash-length given) 0)
       (%native-raise
        (string-append name ": options are given both as a hash and as keywords: "
                       "pass them all as keywords, "
                       (%keyword-form name arguments
                                      (append (%option-names legacy) (%option-names given)))))]
      [else
       (%deprecated-options name (%keyword-form name arguments (%option-names legacy)))
       legacy])))

(define (fs-read path [legacy-options #f] #:start [start void] #:end [end void])
  (%native "fs-read"
           (hash-insert (%tool-options "fs-read" "path" legacy-options 'start start 'end end)
                        'path path)))

(define (fs-grep pattern [legacy-options #f]
                 #:path [path void] #:glob [glob void] #:type [file-type void]
                 #:case [case-mode void] #:literal [literal void] #:word [word void]
                 #:multiline [multiline void] #:context [context void]
                 #:before [before void] #:after [after void] #:hidden [hidden void]
                 #:gitignore [gitignore void] #:max-results [max-results void]
                 #:max-per-file [max-per-file void] #:max-columns [max-columns void])
  (%native "fs-grep"
           (hash-insert (%tool-options "fs-grep" "pattern" legacy-options
                                  'path path 'glob glob 'type file-type 'case case-mode
                                  'literal literal 'word word 'multiline multiline
                                  'context context 'before before 'after after
                                  'hidden hidden 'gitignore gitignore
                                  'max-results max-results 'max-per-file max-per-file
                                  'max-columns max-columns)
                        'pattern pattern)))

(define (fs-find [legacy-options #f]
                 #:path [path void] #:glob [glob void] #:name [name void]
                 #:kind [kind void] #:ignore-case [ignore-case void]
                 #:max-depth [max-depth void] #:hidden [hidden void]
                 #:gitignore [gitignore void] #:max-results [max-results void])
  (%native "fs-find"
           (%tool-options "fs-find" "" legacy-options
                     'path path 'glob glob 'name name 'kind kind 'ignore-case ignore-case
                     'max-depth max-depth 'hidden hidden 'gitignore gitignore
                     'max-results max-results)))
"#;

/// A tool's JSON reply as a Scheme value: objects become hashes keyed by
/// kebab-case symbols, arrays lists, whole numbers integers, and null `#f`.
pub(super) fn scheme_value(value: Value) -> SteelVal {
    match value {
        Value::Null => SteelVal::BoolV(false),
        Value::Bool(flag) => SteelVal::BoolV(flag),
        Value::Number(number) => number
            .as_i64()
            .and_then(|whole| isize::try_from(whole).ok())
            .map(SteelVal::IntV)
            .or_else(|| number.as_f64().map(SteelVal::NumV))
            .unwrap_or(SteelVal::Void),
        Value::String(text) => SteelVal::StringV(text.into()),
        Value::Array(items) => SteelVal::ListV(items.into_iter().map(scheme_value).collect()),
        Value::Object(fields) => SteelVal::HashMapV(
            Gc::new(
                fields
                    .into_iter()
                    .map(|(key, value)| {
                        let mut name = String::with_capacity(key.len() + 2);
                        for letter in key.chars() {
                            if letter.is_ascii_uppercase() {
                                name.push('-');
                            }
                            name.push(letter.to_ascii_lowercase());
                        }
                        (SteelVal::SymbolV(name.into()), scheme_value(value))
                    })
                    .collect::<steel::HashMap<_, _>>(),
            )
            .into(),
        ),
    }
}

/// Define the native tools in a session's engine. They work in `cwd` and
/// watch `cell` to end with the cell that called them; commands run as
/// `session` says. Returns the kernel's hold on the session's commands. Must
/// be called from within a tokio runtime: commands are spawned and awaited
/// on it.
///
/// # Errors
///
/// The Scheme definitions failed to load.
pub(super) fn register(
    engine: &mut dyn KernelEngine,
    cwd: PathBuf,
    cell: CellSignal,
    handlers: crate::kernel::shared::HostRequestHandlers,
    agent_dir: Option<PathBuf>,
    session: &super::SessionEnvironment,
    refusals: super::contracts::Refusals,
) -> anyhow::Result<BashJobs> {
    let runtime = tokio::runtime::Handle::current();
    let (commands, jobs) = bash::open(runtime.clone(), handlers.clone(), session);
    let files = files::Files::new(cwd, handlers, runtime, agent_dir, &session.admission);
    let admission = session.admission.clone();
    engine.define_primitive(
        "%native-call",
        Arity::Exactly(2),
        Arc::new(move |arguments| {
            let operation = arguments.text(0)?;
            let outcome = arguments
                .data(1)
                .map_err(|error| anyhow!("the options are not plain data: {error}"))
                .and_then(|options| {
                    // A cell left over from an ended lifetime (one that caught its
                    // stop, or woke from a call that ignored it) runs no command and
                    // touches no file: the workspace belongs to the rebuilt session.
                    pa_types::session_scope::ensure_live()?;
                    admission.admit(CallKind::Native {
                        family: NativeFamily::of_native_call(operation),
                        name: operation,
                    })?;
                    Ok(options)
                })
                .and_then(|options| match operation {
                    command if command.starts_with("bash") => {
                        bash::call(&commands, command, options)
                    }
                    file_tool => {
                        let signal = cell.lock().unwrap_or_else(PoisonError::into_inner).clone();
                        let done = files.run(file_tool, &signal, options);
                        // A file the kernel wrote itself: no cached command
                        // result outlives it.
                        if done.is_ok() && matches!(file_tool, "fs-edit" | "fs-write") {
                            commands.wrote();
                        }
                        done
                    }
                });
            Ok(Reply::Data(
                match outcome {
                    Ok(value) => serde_json::json!({ "value": value }),
                    Err(error) => {
                        if error.is::<super::contracts::Undeclared>() {
                            refusals
                                .count(crate::kernel::call_refusals::CallRefusal::UnknownOption);
                        }
                        serde_json::json!({ "error": format!("{operation}: {error:#}") })
                    }
                },
                Shape::Tool,
            ))
        }),
    );
    // Scheme's own `error` prints its message as written data, escaping the
    // line breaks of a reason that spans lines; this raises it as it is.
    define_raise(engine, "%native-raise");
    for (name, source) in [
        ("native", TOOLS),
        ("file", files::TOOLS),
        ("bash", bash::SCHEME),
    ] {
        engine
            .load(source)
            .map_err(|error| anyhow!("the Scheme {name} tools failed to load: {error}"))?;
    }
    Ok(jobs)
}

/// Bind `name` to `call`: a primitive of two strings, an operation and
/// its payload's JSON, answered with the reply's JSON.
pub(super) fn define_request(
    engine: &mut dyn KernelEngine,
    name: &str,
    call: impl Fn(String, String) -> String + Send + Sync + 'static,
) {
    engine.define_primitive(
        name,
        Arity::Exactly(2),
        Arc::new(move |arguments| {
            Ok(Reply::Text(call(
                arguments.text(0)?.to_string(),
                arguments.text(1)?.to_string(),
            )))
        }),
    );
}

/// Bind `name` to the function that raises its one string argument as it
/// is, a Generic error: Scheme's own `error` writes a message as data,
/// escaping its quotes and line breaks.
pub(super) fn define_raise(engine: &mut dyn KernelEngine, name: &str) {
    let who = name.to_string();
    engine.define_primitive(
        name,
        Arity::Exactly(1),
        Arc::new(move |arguments| {
            Err(arguments
                .text(0)
                .map_or_else(|_| format!("{who} takes one string"), str::to_string))
        }),
    );
}
