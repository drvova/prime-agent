//! Relational (logic) programming in the kernel: miniKanren, written in
//! pure Scheme (`logic/kanren.scm`) and loaded like the kernel's other
//! sources, so it compiles into every spare engine (`layout.rs`).
//!
//! - `(mk-== u v)` and `(mk-=/= u v)`: the goals that hold when `u` and `v`
//!   unify, and when they never do;
//! - `(mk-fresh (lambda (x y) goal))`: a goal over new logic variables;
//! - `(mk-conde (list clause ...))`: a goal that holds when any clause does;
//! - `(mk-run count (lambda (q) goal))` and `(mk-run* (lambda (q) goal))`:
//!   at most `count` answers, or all of them, with unbound variables named
//!   `_.0`, `_.1`, ...;
//! - `mk-conso`, `mk-appendo`, `mk-membero`: the standard relations.
//!
//! The forms are functions, not miniKanren's macros. A macro would bypass
//! the call contracts (`contracts.rs` checks a call of a defined function;
//! a macro use is never a call), and the kernel's sources publish values
//! only, never syntax, to the cells' environment (`chez/prelude/core.ss`
//! `%publish!`). So `mk-fresh` and the runs take a lambda whose parameters
//! are the new variables, and `mk-conde` takes its clauses as one list:
//! every name is checked as any kernel function is, none takes a rest
//! argument, and a cell reaches only these names and the source's `%`
//! helpers, as with every kernel source. The `mk-` prefix keeps the
//! function forms apart from the macro forms a model knows from the
//! miniKanren literature, which would not read here.
//!
//! A search is ordinary Scheme in its cell: a run that never ends is
//! stopped with its cell at the next timer slice, and its answers count
//! toward the cell's heap like any other value. Each run sends a
//! `logic.used` count (adoption telemetry, never a term), which a session
//! without it ignores.

#[cfg(test)]
mod tests;

/// The Scheme side, loaded after the host bridge (its `logic.used` count
/// goes through `%host-request`).
pub(super) const KANREN: &str = include_str!("logic/kanren.scm");
