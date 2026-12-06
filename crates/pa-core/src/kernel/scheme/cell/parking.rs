//! A background cell that waits on the host leaves the engine.
//!
//! A cell whose call returned (it outlived its yield window) and that then
//! waits for a host request's reply does not hold the session's engine for
//! the wait: `%host-await-any` answers it with a park
//! ([`super::super::host_requests`]), the cell's Scheme captures its
//! continuation and leaves the engine (`chez/kernel.ss` `%cell-park`), and
//! its thread lets the engine go. The thread then waits for the reply off
//! the engine, takes the engine again, and the cell goes on from where it
//! parked (`%kernel-cell-resume`) with the reply, until it ends or parks
//! again. A cell waiting in its call when the window ends parks then.
//!
//! Meanwhile the session's other cells run. A parked cell is an ordinary
//! continuation of the session's one environment, so when it goes on it sees
//! what those cells defined since (a later `define` of a name it calls
//! replaces it for the parked cell too), as an `async` function sees what
//! ran during its `await`. A background cell that computes, or waits in a
//! native (`bash`, `job-wait`, a sleep), still holds the engine.
//!
//! A parked cell that is stopped (`job-cancel`, its kernel's end) is never
//! resumed: its requests end with its signal, and its continuation is
//! dropped from the engine.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, PoisonError};

/// What runs a cell's next stretch on the engine.
#[derive(Debug, Clone)]
pub(super) enum Stretch {
    /// The cell's code, from its start.
    Start(String),
    /// The parked cell going on with its wait's reply.
    Resume(String),
    /// The stopped parked cell's continuation dropped.
    Drop,
}

/// Where a cell stands with the engine.
#[derive(Default)]
pub(super) struct Parking {
    /// The cell's call returned: it waits on the host off the engine.
    background: AtomicBool,
    /// Told when the cell moves to the background, which ends a wait on the
    /// engine.
    moved: tokio::sync::Notify,
    /// The tickets the cell parked on, from its park until its thread takes them.
    parked: Mutex<Option<Vec<u64>>>,
    /// The cell is off the engine, waiting for its reply.
    off_engine: AtomicBool,
}

impl Parking {
    /// The cell's call returned: from now on it parks to wait.
    pub(super) fn move_to_background(&self) {
        self.background.store(true, Ordering::SeqCst);
        self.moved.notify_waiters();
    }

    pub(super) fn in_background(&self) -> bool {
        self.background.load(Ordering::SeqCst)
    }

    /// Resolves once the cell moves to the background (at once if it has).
    pub(super) async fn moved(&self) {
        let moved = self.moved.notified();
        tokio::pin!(moved);
        moved.as_mut().enable();
        if !self.in_background() {
            moved.await;
        }
    }

    /// The cell parks on `tickets`.
    pub(super) fn park(&self, tickets: Vec<u64>) {
        *self.parked.lock().unwrap_or_else(PoisonError::into_inner) = Some(tickets);
    }

    /// The tickets the cell parked on in the stretch that just ran, if it did.
    pub(super) fn take_parked(&self) -> Option<Vec<u64>> {
        self.parked
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take()
    }

    /// The cell is off the engine (`true`) or back on it.
    pub(super) fn set_off_engine(&self, off: bool) {
        self.off_engine.store(off, Ordering::SeqCst);
    }

    /// Whether the cell waits off the engine now.
    pub(super) fn is_off_engine(&self) -> bool {
        self.off_engine.load(Ordering::SeqCst)
    }
}
