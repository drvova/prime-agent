//! Per-thread activation: a thread must be active to enter Scheme, and should be inactive
//! whenever it is not running Scheme, because Chez collects only once every active thread has
//! reached Scheme's rendezvous; an active thread parked in Rust code stops every collection
//! (and so every allocating thread) in the process.

use std::cell::Cell;
use std::marker::PhantomData;

use crate::boot::{self, BootError};
use crate::ffi;

thread_local! {
    /// How many `Activation`s this thread holds; it is active while this is above zero.
    static DEPTH: Cell<usize> = const { Cell::new(0) };
    /// Set once Chez created a thread context for this thread, so the context is destroyed
    /// when the thread exits.
    static CONTEXT: Cell<Option<OwnedContext>> = const { Cell::new(None) };
}

/// Proof that the current thread may enter Scheme. Activates the thread on creation (booting
/// Chez first if needed) and deactivates it when the last activation on the thread drops,
/// including during unwinding. Activations nest. It is neither `Send` nor `Sync`, so a
/// `&Activation` always names the current thread.
///
/// Hold one only while running Scheme: an activation kept across a blocking wait in Rust
/// stalls every other thread's garbage collection.
#[derive(Debug)]
pub struct Activation {
    _not_send: PhantomData<*const ()>,
}

impl Activation {
    /// Activates the current thread.
    ///
    /// # Errors
    /// [`BootError`] when Chez cannot be booted.
    pub fn enter() -> Result<Self, BootError> {
        boot::runtime()?;
        let depth = DEPTH.get();
        if depth == 0 {
            // SAFETY: Chez is booted; activating the calling thread has no other precondition.
            let created = unsafe { ffi::Sactivate_thread() } != 0;
            if created {
                CONTEXT.set(Some(OwnedContext));
            }
        }
        DEPTH.set(depth + 1);
        Ok(Self {
            _not_send: PhantomData,
        })
    }
}

impl Drop for Activation {
    fn drop(&mut self) {
        let depth = DEPTH.get() - 1;
        DEPTH.set(depth);
        if depth == 0 {
            // SAFETY: this thread is active (the outermost activation is dropping) and no
            // Scheme frame is on its stack, since Rust code is running here.
            unsafe { ffi::Sdeactivate_thread() };
        }
    }
}

/// A thread context Chez created for this thread; destroyed when the thread exits, so a
/// thread that ran Scheme does not leave its context behind.
struct OwnedContext;

impl Drop for OwnedContext {
    fn drop(&mut self) {
        // SAFETY: runs at thread exit, after every `Activation` on the thread dropped. The
        // context must be active to be destroyed; Sdestroy_thread deactivates and frees it.
        unsafe {
            ffi::Sactivate_thread();
            ffi::Sdestroy_thread();
        }
    }
}
