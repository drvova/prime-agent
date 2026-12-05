//! Deprecated kernel names: a function renamed or folded into another keeps
//! its old name as an alias for one release.
//!
//! [`ALIASES`] (`deprecated/aliases.txt`) is the one list of them: each old
//! name with the call that replaces it. An alias is an ordinary definition in
//! its topic's Scheme source, loaded through `KernelEngine::load` with the old
//! parameter list, whose body first calls `%deprecated` with its old name and then
//! the new function. The first call of each alias in a kernel prints one line
//! to the cell's output naming the replacement; later calls print nothing.
//! The reference, the system prompt and `api-help` never name an alias, and
//! `tests/prompt_guards.rs` holds the list to the sources.
//!
//! `bash` and the `fs-*` tools took their options as one hash before they took
//! keywords, and still take the hash for one release: `%deprecated-options`
//! tells the same notice, once per kernel and function, naming the keyword
//! form of the call.
//!
//! Each notice told is also heard by the session's
//! [`super::DeprecatedNameObserver`] (its telemetry): the alias's name,
//! `options:<function>` for an options hash, and `semantics:<path>` for the
//! prelude's compatibility paths (`chez/prelude/define.ss`
//! `%semantics-notice`, which reports through `%semantics-used`).

use std::collections::BTreeSet;
use std::fmt::Write;
use std::sync::{Arc, Mutex, PoisonError};

use anyhow::anyhow;

use super::engine::{Arity, KernelEngine, Reply};

/// The deprecated names and their replacements, one `old-name replacement`
/// per line; `#` starts a comment line.
const ALIASES: &str = include_str!("deprecated/aliases.txt");

/// The Steel dialect's names kept for one release (`deprecated/dialect.scm`),
/// loaded after the kernel's own sources so none of them calls one.
pub(super) const DIALECT: &str = include_str!("deprecated/dialect.scm");

/// `(%deprecated name)`: print the notice for `name` the first time.
/// `(%deprecated-options name form)`: print the notice for `name`'s options
/// hash, naming `form`, the call's keyword form, the first time.
pub(super) const SCHEME: &str = r"
(define (%deprecated name)
  (let ([notice (%deprecation-notice name)])
    (when (> (string-length notice) 0) (displayln notice))))

(define (%deprecated-options name form)
  (let ([notice (%options-notice name form)])
    (when (> (string-length notice) 0) (displayln notice))))
";

/// The prelude's compatibility paths (`chez/prelude/define.ss`
/// `%semantics-notice`), the only subjects `%semantics-used` reports.
const SEMANTICS_PATHS: [&str; 7] = [
    "keyword",
    "void",
    "sort",
    "parameters",
    "error",
    "struct",
    "with-handler",
];

/// The line that tells `subject` is deprecated, naming `replacement`.
fn notice(subject: &str, replacement: Option<&str>) -> String {
    match replacement {
        Some(new) => {
            format!("{subject} is deprecated and goes away in the next release: use {new}")
        }
        None => format!("{subject} is deprecated and goes away in the next release"),
    }
}

/// The line of [`ALIASES`] for `name`: its name and its replacement.
fn alias(name: &str) -> Option<(&'static str, &'static str)> {
    ALIASES
        .lines()
        .filter(|line| !line.starts_with('#'))
        .find_map(|line| line.split_once(' ').filter(|(old, _)| *old == name))
}

/// Define `%deprecated` in a session's `engine`. Each engine tells each name
/// once, and `observer` hears each name it tells.
///
/// # Errors
///
/// The Scheme definition failed to load.
pub(super) fn register(
    engine: &mut dyn KernelEngine,
    observer: Option<super::DeprecatedNameObserver>,
) -> anyhow::Result<()> {
    let told: Arc<Mutex<BTreeSet<String>>> = Arc::default();
    let first = move |subject: &str| {
        told.lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(subject.to_string())
    };
    let first_options = first.clone();
    let heard = move |name: &str| {
        if let Some(observer) = &observer {
            observer(name);
        }
    };
    let heard_options = heard.clone();
    let heard_semantics = heard.clone();
    engine.define_primitive(
        "%deprecation-notice",
        Arity::Exactly(1),
        Arc::new(move |arguments| {
            let name = arguments.text(0)?;
            if !first(name) {
                return Ok(Reply::Text(String::new()));
            }
            // The guard in `tests/prompt_guards.rs` lists every caller.
            let alias = alias(name);
            if let Some((name, _)) = alias {
                heard(name);
            }
            Ok(Reply::Text(notice(name, alias.map(|(_, new)| new))))
        }),
    );
    engine.define_primitive(
        "%options-notice",
        Arity::Exactly(2),
        Arc::new(move |arguments| {
            let function = arguments.text(0)?;
            let subject = format!("{function}'s options hash");
            if !first_options(&subject) {
                return Ok(Reply::Text(String::new()));
            }
            heard_options(&format!("options:{function}"));
            Ok(Reply::Text(notice(&subject, Some(arguments.text(1)?))))
        }),
    );
    // The prelude tells its paths' notices itself, once per kernel, and
    // reports each one here.
    engine.define_primitive(
        "%semantics-used",
        Arity::Exactly(1),
        Arc::new(move |arguments| {
            let subject = arguments.text(0)?;
            if SEMANTICS_PATHS.contains(&subject) {
                heard_semantics(&format!("semantics:{subject}"));
            }
            Ok(Reply::Void)
        }),
    );
    // The keyword form of a call to `name` with its `arguments`, naming the
    // options in `options` (sorted, each once).
    engine.define_primitive(
        "%keyword-form",
        Arity::Exactly(3),
        Arc::new(|arguments| {
            let options: BTreeSet<String> = arguments.texts(2)?.into_iter().collect();
            let mut form = format!("({}", arguments.text(0)?);
            let given = arguments.text(1)?;
            if !given.is_empty() {
                form.push(' ');
                form.push_str(given);
            }
            for option in options {
                let _ = write!(form, " {option}: value");
            }
            form.push(')');
            Ok(Reply::Text(form))
        }),
    );
    engine
        .load(SCHEME)
        .map_err(|error| anyhow!("the deprecated-name notice failed to load: {error}"))
}

#[cfg(test)]
mod tests;
