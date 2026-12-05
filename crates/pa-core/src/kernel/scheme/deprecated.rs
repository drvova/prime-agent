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
//! Each notice told is also heard by the session's
//! [`super::DeprecatedNameObserver`] (its telemetry): the alias's name.

use std::collections::BTreeSet;
use std::sync::{Arc, Mutex, PoisonError};

use anyhow::anyhow;

use super::engine::{Arity, KernelEngine, Reply};

/// The deprecated names and their replacements, one `old-name replacement`
/// per line; `#` starts a comment line.
const ALIASES: &str = include_str!("deprecated/aliases.txt");

/// `(%deprecated name)`: print the notice for `name` the first time.
pub(super) const SCHEME: &str = r"
(define (%deprecated name)
  (let ([notice (%deprecation-notice name)])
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
    let heard = move |name: &str| {
        if let Some(observer) = &observer {
            observer(name);
        }
    };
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
    engine
        .load(SCHEME)
        .map_err(|error| anyhow!("the deprecated-name notice failed to load: {error}"))
}

#[cfg(test)]
mod tests;
