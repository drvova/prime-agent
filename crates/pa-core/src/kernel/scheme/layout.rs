//! The kernel's layout: the steps of a session's build (`super::build`)
//! that are the same in every session, in the build's order. A spare engine
//! takes them ahead of any session (`chez/kernel.rs`): it binds each
//! primitive's name, each session value's name to `#f`, and compiles and
//! runs every one of the kernel's own sources, behind their call contracts.
//! Nothing of a session is in it: a primitive's name calls the primitive
//! the engine's table holds under that name when it is called, and the
//! table is empty until a session's build fills it.
//!
//! The session that takes the spare runs its build as any other: each
//! primitive's body (made from the session's handlers, its call policy, its
//! directory) goes into the table, its values are bound, and its own
//! sources (an MCP server's kept functions, its skills) are loaded; a step
//! listed here is not done again. A name a session's step binds that a
//! later listed source also defines is bound as the build's order binds
//! it: the source runs again, or its definitions are copied to the cells
//! again.
//!
//! A step of the build that is not listed is done by the session, so the
//! list only saves work; a listed step the build no longer takes would be
//! left in every spare, and `chez/kernel.rs`
//! `a_session_on_a_spare_compiles_no_kernel_source` fails for it.

use super::engine::Step;
use super::{
    api_help, cell, deprecated, host_api, host_requests, jobs, mcp, native, rizin, scheduler,
};

/// The kernel's layout, in the order of the session's build.
pub(super) fn steps() -> Vec<Step> {
    let mut steps = vec![
        Step::Primitive(host_requests::SUBMIT),
        Step::Primitive(host_requests::AWAIT_ANY),
        Step::Primitive(host_requests::WITHDRAW),
        Step::Primitive(scheduler::NOTE),
        Step::Text(scheduler::CONCURRENCY),
        Step::Text("%session-cwd"),
        Step::Text("%session-id"),
        Step::Text("%session-artifact-dir"),
        Step::Own("%contract-refusal"),
        Step::Primitive("%raise"),
        Step::Source(super::LANGUAGE),
        Step::Source(scheduler::SCHEME),
        Step::Primitive("%deprecation-notice"),
        Step::Source(deprecated::SCHEME),
        Step::Own("%cell-write"),
        Step::Primitive("%cell"),
        Step::Source(cell::CELL_API),
        Step::Primitive("%harness-call"),
        Step::Primitive("%reuse-report"),
        Step::Primitive("%worktree-call"),
        Step::Primitive("%hypotheses-call"),
        Step::Primitive("%fresh-id"),
        Step::Primitive("%utc-after"),
    ];
    steps.extend(host_api::SOURCES.map(|(_, source)| Step::Source(source)));
    steps.extend([
        Step::Primitive("%api-help-text"),
        Step::Primitive("%api-search-text"),
        Step::Source(api_help::SCHEME),
        Step::Primitive("%native-call"),
        Step::Primitive("%native-raise"),
    ]);
    steps.extend(native::SOURCES.map(|(_, source)| Step::Source(source)));
    steps.extend([
        Step::Primitive("%mcp-call"),
        Step::Primitive("%mcp-raise"),
        Step::Source(mcp::API),
        Step::Primitive("%rz-call"),
        Step::Source(rizin::API),
        Step::Source(jobs::API),
        Step::Source(scheduler::READ_ONLY),
        Step::Primitive("%skills-unavailable-json"),
        Step::Source(super::SESSION_INFO),
    ]);
    steps
}
