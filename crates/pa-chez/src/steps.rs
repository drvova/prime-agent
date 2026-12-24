//! A cell's compute budget, counted in timer ticks.
//!
//! A cell runs in timer slices (`runtime.ss` `run-cell`); at the end of each, the runtime adds
//! the slice's ticks to the steps of the cell running on its thread (`pa_chez_step_slice`) and
//! stops the cell once they pass the budget's limit. A tick is Chez's unit of work for its timer
//! (about one procedure call or loop iteration), so the budget measures Scheme computation:
//! time a cell spends blocked in a host function, or in native code, takes no ticks. Steps are
//! counted a slice at a time, so a cell stops within one slice past its limit.

use std::cell::Cell;
use std::ffi::c_int;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;

/// The limit an unlimited budget holds: no cell counts this many steps.
const UNLIMITED: u64 = u64::MAX;

/// What a [`StepBudget`] shares between its clones.
#[derive(Debug)]
struct Shared {
    /// The most steps a cell may take.
    limit: AtomicU64,
    /// The steps the cell running with the budget has taken, or the last one took.
    used: AtomicU64,
    /// Whether the cell running with the budget, or the last one, was stopped by it.
    exhausted: AtomicBool,
}

/// A cell's compute budget: the most timer ticks ("steps") a cell run with it may take before
/// it stops with [`CellOutcome::StepBudgetExhausted`](crate::CellOutcome::StepBudgetExhausted).
/// Cloning shares the budget, so a host function the cell calls can read what the cell has
/// used and change the limit while it runs; a changed limit applies from the cell's next slice.
/// Each cell run with it counts its own steps from zero.
#[derive(Debug, Clone)]
pub struct StepBudget(Arc<Shared>);

impl StepBudget {
    /// A budget of `limit` steps.
    #[must_use]
    pub fn new(limit: u64) -> Self {
        Self(Arc::new(Shared {
            limit: AtomicU64::new(limit),
            used: AtomicU64::new(0),
            exhausted: AtomicBool::new(false),
        }))
    }

    /// A budget no cell exhausts.
    #[must_use]
    pub fn unlimited() -> Self {
        Self::new(UNLIMITED)
    }

    /// The most steps a cell may take.
    #[must_use]
    pub fn limit(&self) -> u64 {
        self.0.limit.load(Ordering::SeqCst)
    }

    /// Sets the most steps a cell may take: the cell running with the budget stops at its next
    /// slice once it has taken more.
    pub fn set_limit(&self, steps: u64) {
        self.0.limit.store(steps, Ordering::SeqCst);
    }

    /// The steps the cell running with this budget has taken so far, or the last one took.
    #[must_use]
    pub fn used(&self) -> u64 {
        self.0.used.load(Ordering::SeqCst)
    }

    /// Whether the cell running with this budget, or the last one, was stopped by it.
    #[must_use]
    pub fn is_exhausted(&self) -> bool {
        self.0.exhausted.load(Ordering::SeqCst)
    }
}

thread_local! {
    /// The budget of the cell running on this thread.
    static CURRENT: Cell<Option<Arc<Shared>>> = const { Cell::new(None) };
}

/// Installs `budget` as this thread's running cell's budget, its count at zero, until the
/// guard drops.
pub(crate) struct Running;

impl Running {
    pub(crate) fn enter(budget: &StepBudget) -> Self {
        budget.0.used.store(0, Ordering::SeqCst);
        budget.0.exhausted.store(false, Ordering::SeqCst);
        CURRENT.set(Some(Arc::clone(&budget.0)));
        Self
    }
}

impl Drop for Running {
    fn drop(&mut self) {
        CURRENT.set(None);
    }
}

/// `pa_chez_step_slice`: counts a finished slice of `ticks` against the budget of the cell on
/// this thread; 1 when the cell has now taken more steps than its limit, which marks the budget
/// exhausted.
pub(crate) extern "C" fn step_slice(ticks: usize) -> c_int {
    let budget = CURRENT.take();
    let exhausted = budget.as_ref().is_some_and(|budget| {
        let ticks = u64::try_from(ticks).unwrap_or(u64::MAX);
        let used = budget
            .used
            .fetch_add(ticks, Ordering::SeqCst)
            .saturating_add(ticks);
        let over = used > budget.limit.load(Ordering::SeqCst);
        if over {
            budget.exhausted.store(true, Ordering::SeqCst);
        }
        over
    });
    CURRENT.set(budget);
    c_int::from(exhausted)
}
