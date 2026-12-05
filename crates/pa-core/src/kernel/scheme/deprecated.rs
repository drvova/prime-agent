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

/// The line that tells `subject` is deprecated, naming `replacement`.
fn notice(subject: &str, replacement: Option<&str>) -> String {
    match replacement {
        Some(new) => {
            format!("{subject} is deprecated and goes away in the next release: use {new}")
        }
        None => format!("{subject} is deprecated and goes away in the next release"),
    }
}

/// The replacement [`ALIASES`] names for `name`.
fn replacement(name: &str) -> Option<&'static str> {
    ALIASES
        .lines()
        .filter(|line| !line.starts_with('#'))
        .find_map(|line| line.split_once(' ').filter(|(old, _)| *old == name))
        .map(|(_, new)| new)
}

/// Define `%deprecated` in a session's `engine`. Each engine tells each name
/// once.
///
/// # Errors
///
/// The Scheme definition failed to load.
pub(super) fn register(engine: &mut dyn KernelEngine) -> anyhow::Result<()> {
    let told: Arc<Mutex<BTreeSet<String>>> = Arc::default();
    let first = move |subject: &str| {
        told.lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(subject.to_string())
    };
    let first_options = first.clone();
    engine.define_primitive(
        "%deprecation-notice",
        Arity::Exactly(1),
        Arc::new(move |arguments| {
            let name = arguments.text(0)?;
            Ok(Reply::Text(if first(name) {
                // The guard in `tests/prompt_guards.rs` lists every caller.
                notice(name, replacement(name))
            } else {
                String::new()
            }))
        }),
    );
    engine.define_primitive(
        "%options-notice",
        Arity::Exactly(2),
        Arc::new(move |arguments| {
            let subject = format!("{}'s options hash", arguments.text(0)?);
            Ok(Reply::Text(if first_options(&subject) {
                notice(&subject, Some(arguments.text(1)?))
            } else {
                String::new()
            }))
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
