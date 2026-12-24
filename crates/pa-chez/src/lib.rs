//! Chez Scheme 10.4.1, embedded in-process: the one crate that owns the unsafe FFI to it.
//!
//! Chez supports one instance per process, shared by every thread. This crate boots it lazily
//! from boot files embedded at build time ([`boot`]), activates threads for it
//! ([`Activation`]), confines code to per-session environments ([`Sandbox`]), runs cells in
//! them with cancellation and a compute budget ([`Sandbox::run_cell`], [`CancelToken`],
//! [`StepBudget`]), lets cells call Rust ([`HostFunction`]), and caps the heap
//! ([`set_heap_cap`]). See README.md for scope and non-goals.

mod boot;
mod cancel;
mod collection;
mod ffi;
mod heap;
mod host;
mod sandbox;
mod steps;
mod thread;

pub use boot::{boot, set_fatal_exit_hook, BootError};
pub use cancel::CancelToken;
pub use heap::{set_heap_cap, HeapCap};
pub use host::{HostFunction, HostResult};
pub use sandbox::{CellOutcome, CellReport, Sandbox, SandboxError};
pub use steps::StepBudget;
pub use thread::Activation;
