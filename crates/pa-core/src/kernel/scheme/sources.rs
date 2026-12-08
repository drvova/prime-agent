//! The kernel's own Scheme sources, in one table: the prelude every sandbox
//! evaluates (`chez/prelude/`), `chez/kernel.ss`, and every source a
//! session's build loads behind its call contracts (`super::build`, in the
//! order `super::layout` lists). Each row is embedded from its file under
//! `src/kernel/scheme/`; a module that loads one reads it here by name.
//!
//! What a session brings (an MCP server's generated functions, its skills)
//! is not here: it is built or read per session.

/// One of the kernel's Scheme sources.
#[derive(Debug, PartialEq, Eq)]
pub(super) struct Source {
    /// The name it is read by: its path without the extension.
    pub(super) name: &'static str,
    /// Its file, relative to `src/kernel/scheme/`.
    pub(super) path: &'static str,
    /// Its text, as the file holds it.
    pub(super) text: &'static str,
}

/// A row of [`SOURCES`]: the file at `$path`, read by `$name`.
macro_rules! source {
    ($name:literal, $path:literal) => {
        Source {
            name: $name,
            path: $path,
            text: include_str!($path),
        }
    };
}

/// Every source of the kernel.
const SOURCES: &[Source] = &[
    source!("chez/prelude/core", "chez/prelude/core.ss"),
    source!("chez/prelude/print", "chez/prelude/print.ss"),
    source!("chez/prelude/errors", "chez/prelude/errors.ss"),
    source!("chez/prelude/define", "chez/prelude/define.ss"),
    source!("chez/prelude/read", "chez/prelude/read.ss"),
    source!("chez/prelude/scope", "chez/prelude/scope.ss"),
    source!("chez/prelude/hash", "chez/prelude/hash.ss"),
    source!("chez/prelude/json", "chez/prelude/json.ss"),
    source!("chez/prelude/checks", "chez/prelude/checks.ss"),
    source!("chez/prelude/numbers", "chez/prelude/numbers.ss"),
    source!("chez/prelude/lists", "chez/prelude/lists.ss"),
    source!("chez/prelude/strings", "chez/prelude/strings.ss"),
    source!("chez/prelude/vectors", "chez/prelude/vectors.ss"),
    source!("chez/prelude/ports", "chez/prelude/ports.ss"),
    source!("chez/prelude/builtins", "chez/prelude/builtins.ss"),
    source!("chez/prelude/names", "chez/prelude/names.ss"),
    source!("chez/kernel", "chez/kernel.ss"),
    source!("language", "language.scm"),
    source!("scheduler/fan_out", "scheduler/fan_out.scm"),
    source!("deprecated/notice", "deprecated/notice.scm"),
    source!("cell/api", "cell/api.scm"),
    source!("host_api/bridge", "host_api/bridge.scm"),
    source!("host_api/hypothesis", "host_api/hypothesis.scm"),
    source!("host_api/rlm", "host_api/rlm.scm"),
    source!("host_api/agents", "host_api/agents.scm"),
    source!("host_api/session", "host_api/session.scm"),
    source!("host_api/interaction", "host_api/interaction.scm"),
    source!("host_api/web", "host_api/web.scm"),
    source!("host_api/worktree", "host_api/worktree.scm"),
    source!("host_api/harness", "host_api/harness.scm"),
    source!("host_api/events", "host_api/events.scm"),
    source!("api_help", "api_help.scm"),
    source!("native/tools", "native/tools.scm"),
    source!("native/files", "native/files.scm"),
    source!("native/bash", "native/bash.scm"),
    source!("mcp/api", "mcp/api.scm"),
    source!("rizin/api", "rizin/api.scm"),
    source!("jobs/api", "jobs/api.scm"),
    source!("scheduler/read_only", "scheduler/read_only.scm"),
    source!("session_info", "session_info.scm"),
];

/// The source named `name`; evaluated at compile time where it is a
/// constant's value, so a name the table does not hold fails the build.
pub(super) const fn named(name: &str) -> &'static Source {
    let name = name.as_bytes();
    let mut row = 0;
    'rows: while row < SOURCES.len() {
        let candidate = SOURCES[row].name.as_bytes();
        row += 1;
        if candidate.len() != name.len() {
            continue;
        }
        let mut at = 0;
        while at < name.len() {
            if candidate[at] != name[at] {
                continue 'rows;
            }
            at += 1;
        }
        return &SOURCES[row - 1];
    }
    panic!("no kernel source has that name");
}
