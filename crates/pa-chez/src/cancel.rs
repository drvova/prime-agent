//! Stopping a running cell from another thread.
//!
//! Chez has no way to interrupt another thread, so a cell runs in timer slices and checks the
//! token of the cell running on its own thread at the end of each (`pa_chez_cancel_requested`).

use std::cell::Cell;
use std::ffi::c_int;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

/// A cell's stop request, shared between the thread running the cell and the threads that may
/// stop it. Cloning shares the request.
#[derive(Debug, Clone, Default)]
pub struct CancelToken(Arc<AtomicBool>);

impl CancelToken {
    /// A token that has not been cancelled.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// Asks the cell running with this token to stop. It stops at its next slice boundary
    /// (about 0.1 ms of work); code blocked in a host function stops once that returns.
    pub fn cancel(&self) {
        self.0.store(true, Ordering::SeqCst);
    }

    /// Whether [`cancel`](Self::cancel) was called.
    #[must_use]
    pub fn is_cancelled(&self) -> bool {
        self.0.load(Ordering::SeqCst)
    }
}

thread_local! {
    /// The token of the cell running on this thread.
    static CURRENT: Cell<Option<Arc<AtomicBool>>> = const { Cell::new(None) };
}

/// Installs `token` as this thread's running cell's token until the guard drops.
pub(crate) struct Running;

impl Running {
    pub(crate) fn enter(token: &CancelToken) -> Self {
        CURRENT.set(Some(Arc::clone(&token.0)));
        Self
    }
}

impl Drop for Running {
    fn drop(&mut self) {
        CURRENT.set(None);
    }
}

/// `pa_chez_cancel_requested`: 1 when the cell on this thread was asked to stop.
pub(crate) extern "C" fn cancel_requested() -> c_int {
    let flag = CURRENT.take();
    let cancelled = flag
        .as_ref()
        .is_some_and(|flag| flag.load(Ordering::SeqCst));
    CURRENT.set(flag);
    c_int::from(cancelled)
}
