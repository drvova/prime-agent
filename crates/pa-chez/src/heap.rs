//! The soft heap cap: a process-wide limit on Chez's heap that stops cells instead of letting
//! the process run out of memory.
//!
//! Chez counts allocation for the whole process, not per thread or per sandbox, so the cap is
//! process-wide. Each time Chez's allocation trips a collection (every 32 MiB allocated, see
//! `collection.rs`), the runtime collects; when the heap is still over the cap after a full
//! collection, every cell running at that moment stops at its next slice boundary with
//! [`CellOutcome::HeapCapExceeded`](crate::CellOutcome::HeapCapExceeded). The stopped cells'
//! data is then garbage, so the next cell runs normally. A single allocation is not
//! interruptible: one request larger than the remaining room (`(make-vector 200000000)`) is
//! made before any check runs, so callers bound allocation sizes themselves.

use std::sync::atomic::{AtomicU64, Ordering};

/// The process's heap cap for Chez Scheme.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HeapCap {
    /// No cap (the default): the heap grows until the process runs out of memory, which ends
    /// it through the fatal-exit path.
    Unlimited,
    /// Stop running cells once the heap stays above this many bytes after a full collection.
    Bytes(u64),
}

static CAP_BYTES: AtomicU64 = AtomicU64::new(0);

/// Sets the process-wide heap cap. It applies from the next collection Chez's allocation
/// trips; setting it does not need Chez to be booted.
pub fn set_heap_cap(cap: HeapCap) {
    let bytes = match cap {
        HeapCap::Unlimited => 0,
        HeapCap::Bytes(bytes) => bytes.max(1),
    };
    CAP_BYTES.store(bytes, Ordering::SeqCst);
}

/// `pa_chez_heap_cap`: the cap in bytes, 0 for none.
pub(crate) extern "C" fn cap_bytes() -> usize {
    usize::try_from(CAP_BYTES.load(Ordering::SeqCst)).unwrap_or(usize::MAX)
}
