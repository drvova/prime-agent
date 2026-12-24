//! The kernel's deprecated names: the evidence the release that deletes them reads.

use super::{free_string, required, EventRule};

/// A kernel told its one-time notice for a deprecated name (v2): a renamed function's alias, as
/// the kernel's `deprecated/aliases.txt` lists it. Once per kernel and name. The name is drawn from the kernel's own fixed
/// list, never from a cell's text.
pub(super) const KERNEL_DEPRECATED_ALIAS_USED: EventRule = EventRule {
    name: "kernel deprecated alias used",
    since: 2,
    properties: &[("alias", required(free_string(64)))],
};
