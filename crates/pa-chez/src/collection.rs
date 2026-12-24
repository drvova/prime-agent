//! When the shared heap is collected, and how much of it: the policy behind the runtime's
//! collect-request handler (`src/runtime.ss`).
//!
//! Every session's cells share one Chez heap, and Chez's collector stops every active thread
//! while it runs, so a collection's pause is every running cell's pause. A pause costs about
//! the live data in the generations it collects. Chez collects nothing incrementally or
//! concurrently, and its parallel collection does not split one session's data: its sweepers
//! divide the work by the thread that allocated each segment. Chez's own handler (`(collect)`)
//! collects generation `g` every `4^g` trips and the oldest generation whenever the whole heap
//! doubled since the last full collection, garbage included. A session holding a large live
//! set then has it traced again on each step of its way to the oldest generation, and again
//! whenever another session's garbage doubles the heap: hundreds of milliseconds each time, in
//! every other session's cells.
//!
//! This policy keeps each pause about the size of recent allocation instead of the heap's, and
//! traces long-lived data again only once a good part of it has died:
//!
//! - Collections trip every [`TRIP_BYTES`]. The young generations (`0` to `OLD - 1`) age as
//!   Chez's do: generation `g` is collected, into `g + 1`, every `RADIX^g` trips.
//! - Once the young generations hold [`TENURE_BYTES`], everything young is moved to the old
//!   generation ([`OLD`]) in one collection, so a large live set is traced once on its way
//!   there, not once per generation.
//! - The old generation is collected, its survivors moved to the oldest
//!   ([`MAX_GENERATION`]), once it holds more than the larger of [`OLD_FLOOR_BYTES`] and the
//!   oldest generation's live data. That collection traces only what reached the old
//!   generation since the last one: data that lived long enough to be tenured and then died
//!   is reclaimed there without tracing the long-lived data in the oldest generation. It is
//!   made at a trip that did not tenure, so the two collections' pauses never add up.
//! - The oldest generation is collected (a full collection, the only one that traces the
//!   long-lived data) only once it holds more than [`HARD_FACTOR`] times what it held after
//!   the last full collection (or [`OLD_FLOOR_BYTES`], when that is more). Data reaches it
//!   only by surviving a collection of the old generation, so it grows slowly, and memory stays
//!   bounded however the live set changes: the old generation holds at most about the oldest
//!   generation's live data, and the oldest at most [`HARD_FACTOR`] times it.
//! - Survivors are copied, which for a dense live set costs about two thirds of marking them in
//!   place, Chez's default for the oldest generation. The heap cap's full collection marks the
//!   oldest generation in place instead, so it needs no room for a copy of the live data.
//!
//! The runtime makes the heap cap's full collection whenever the heap is over the cap. The
//! policy's record of the oldest generation's live data is measured by every full collection,
//! and a full collection the runtime did not make (a sandbox given `collect`) is noticed at the
//! next trip, which then makes one of its own to measure it again.

use std::ffi::c_int;
use std::sync::{Mutex, PoisonError};

/// Bytes allocated between collections (Chez's `collect-trip-bytes`; its default is 8 MiB).
/// A larger trip lets more short-lived data die before a collection copies it.
pub(crate) const TRIP_BYTES: usize = 32 * MIB;

/// The oldest generation (Chez's `collect-maximum-generation`; its default is 4).
pub(crate) const MAX_GENERATION: u8 = OLD + 1;

/// The old generation: tenured data waits here until it has lived through one more
/// collection before it reaches the oldest.
pub(crate) const OLD: u8 = 4;

/// Young generation `g` is collected every `RADIX^g` trips (Chez's
/// `collect-generation-radix`, its default).
const RADIX: u64 = 4;

/// Young data at which everything young is moved to the old generation at once.
const TENURE_BYTES: u64 = 64 * MIB as u64;

/// The old generation's size below which it is not collected, and the oldest generation's
/// live data assumed when it holds less.
const OLD_FLOOR_BYTES: u64 = 64 * MIB as u64;

/// The most the oldest generation may hold, as a multiple of what it held after the last full
/// collection (or [`OLD_FLOOR_BYTES`], when that is more).
const HARD_FACTOR: u64 = 3;

const MIB: usize = 1024 * 1024;

/// What to collect at a trip, before any collection of the old generations.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Young {
    /// Collect generations `0..=g`, each into the next.
    Age(u8),
    /// Collect every young generation into the old one.
    Tenure,
}

/// What to collect after the trip's young collection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Old {
    /// Nothing more.
    Keep,
    /// Collect generations `0..=OLD`, each into the next: the old generation's survivors move
    /// to the oldest.
    Promote,
    /// Collect every generation into the oldest.
    Full,
}

/// The policy's state across collections. Collections are serialized (one thread collects
/// while every other active thread waits), so one instance serves the process.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Policy {
    /// Collections tripped so far.
    trips: u64,
    /// Bytes in the oldest generation after the last full collection.
    oldest_live: u64,
    /// Whether this trip's young collection tenured: the old generation is then collected at
    /// a later trip, so the two collections' pauses never add up.
    tenuring: bool,
}

impl Policy {
    const fn new() -> Self {
        Self {
            trips: 0,
            oldest_live: 0,
            tenuring: false,
        }
    }

    /// The collection to make at a trip, given the bytes in the young generations (`1` and
    /// up; generation 0 is collected every time).
    pub(crate) fn young(&mut self, young_bytes: u64) -> Young {
        self.trips += 1;
        self.tenuring = young_bytes >= TENURE_BYTES;
        if self.tenuring {
            return Young::Tenure;
        }
        let generation = (1..OLD)
            .rev()
            .find(|&g| self.trips.is_multiple_of(RADIX.pow(u32::from(g))))
            .unwrap_or(0);
        Young::Age(generation)
    }

    /// The collection due after the trip's young collection left `old_bytes` in the old
    /// generation and `oldest_bytes` in the oldest.
    pub(crate) fn old(&self, old_bytes: u64, oldest_bytes: u64) -> Old {
        let live = self.oldest_live.max(OLD_FLOOR_BYTES);
        if oldest_bytes > HARD_FACTOR * live {
            Old::Full
        } else if old_bytes > live && !self.tenuring {
            Old::Promote
        } else {
            Old::Keep
        }
    }

    /// Records a full collection that left `oldest_bytes` in the
    /// oldest generation.
    pub(crate) fn full_done(&mut self, oldest_bytes: u64) {
        self.oldest_live = oldest_bytes;
    }
}

static POLICY: Mutex<Policy> = Mutex::new(Policy::new());

fn with_policy<T>(f: impl FnOnce(&mut Policy) -> T) -> T {
    f(&mut POLICY.lock().unwrap_or_else(PoisonError::into_inner))
}

/// The least count Chez's `bytes-allocated` reports for one generation (or the heap) that is a
/// wrap below zero rather than bytes: no heap comes near a quarter of the address space.
const WRAPPED_COUNT: usize = 1 << (usize::BITS - 2);

/// `pa_chez_generation_bytes`: the bytes a generation holds, read from its
/// `(bytes-allocated g)` count.
///
/// Chez computes that count in an unsigned word from the calling thread's view: it adds the
/// segments every thread closed and the calling thread's open ones, and subtracts the
/// generation's mark-bitmap overhead, wherever it lies. Bitmaps another thread's collection
/// left in its own open segment are subtracted without having been added, so in a generation
/// that holds little else the count wraps to just under 2^64 (Chez's `alloc.c`,
/// `S_compute_bytes_allocated`). Such a count is a small negative: the generation holds next to
/// nothing in this view, read as 0. Every count read here stays below [`WRAPPED_COUNT`], so the
/// runtime can sum a few and pass them back as one word.
pub(crate) extern "C" fn generation_bytes(count: usize) -> usize {
    if count >= WRAPPED_COUNT {
        0
    } else {
        count
    }
}

/// `pa_chez_collect_young`: the generation to collect at this trip, `-1` to tenure.
pub(crate) extern "C" fn young(young_bytes: usize) -> isize {
    match with_policy(|policy| policy.young(young_bytes as u64)) {
        Young::Age(generation) => isize::from(generation),
        Young::Tenure => -1,
    }
}

/// `pa_chez_collect_old`: `0` to keep the old generations, `1` to promote the old
/// generation's survivors, `2` for a full collection.
pub(crate) extern "C" fn old(old_bytes: usize, oldest_bytes: usize) -> c_int {
    match with_policy(|policy| policy.old(old_bytes as u64, oldest_bytes as u64)) {
        Old::Keep => 0,
        Old::Promote => 1,
        Old::Full => 2,
    }
}

/// `pa_chez_collect_full_done`: records a full collection.
pub(crate) extern "C" fn full_done(oldest_bytes: usize) {
    with_policy(|policy| policy.full_done(oldest_bytes as u64));
}

/// `pa_chez_collect_trip_bytes`.
pub(crate) extern "C" fn trip_bytes() -> usize {
    TRIP_BYTES
}

/// `pa_chez_collect_max_generation`.
pub(crate) extern "C" fn max_generation() -> usize {
    usize::from(MAX_GENERATION)
}

#[cfg(test)]
mod tests {
    use super::*;

    const MB: u64 = MIB as u64;

    /// A count wrapped below zero reads as an empty generation; any real count is kept.
    /// `usize::MAX - 3583` (3,584 bytes below zero) is a count one thread read while another
    /// held its collection's bitmaps. Summed with the other young generations, a count like it
    /// passed 2^64 and the foreign call refused the sum, raising in whichever session's cell had
    /// tripped the collection.
    #[test]
    fn a_count_wrapped_below_zero_reads_as_an_empty_generation() {
        assert_eq!(
            [
                usize::MAX - 3583,
                usize::MAX,
                WRAPPED_COUNT,
                WRAPPED_COUNT - 1,
                300 * MIB,
                0
            ]
            .map(|count| generation_bytes(count)),
            [0, 0, 0, WRAPPED_COUNT - 1, 300 * MIB, 0]
        );
    }

    /// Young generations age on Chez's schedule: generation `g` every `4^g` trips.
    #[test]
    fn young_generations_age_every_radix_power_of_trips() {
        let mut policy = Policy::new();
        let collected: Vec<Young> = (0..64).map(|_| policy.young(0)).collect();
        let expected: Vec<Young> = (1..=64u64)
            .map(|trip| match trip {
                64 => Young::Age(3),
                16 | 32 | 48 => Young::Age(2),
                trip if trip % 4 == 0 => Young::Age(1),
                _ => Young::Age(0),
            })
            .collect();
        assert_eq!(collected, expected);
    }

    /// A large young set moves to the old generation at once, and the old generation it fills
    /// is collected at the next trip, not in the same pause.
    #[test]
    fn a_large_young_set_is_tenured_and_promoted_at_a_later_trip() {
        let mut policy = Policy::new();
        let decisions = [
            (policy.young(TENURE_BYTES - 1), policy.old(10 * MB, 0)),
            (policy.young(TENURE_BYTES), policy.old(100 * MB, 0)),
            (policy.young(0), policy.old(100 * MB, 0)),
        ];
        assert_eq!(
            decisions,
            [
                (Young::Age(0), Old::Keep),
                (Young::Tenure, Old::Keep),
                (Young::Age(0), Old::Promote),
            ]
        );
    }

    /// The old generation moves to the oldest once it holds more than the oldest generation's
    /// live data (or the floor), so tenured data that died is reclaimed without a full
    /// collection; the oldest is collected only past `HARD_FACTOR` times its live data, which
    /// each full collection measures again.
    #[test]
    fn the_old_generation_is_promoted_and_the_oldest_collected_only_past_its_bound() {
        let mut policy = Policy::new();
        policy.full_done(300 * MB);
        let before = [
            policy.old(300 * MB, 600 * MB),
            policy.old(301 * MB, 600 * MB),
            policy.old(10 * MB, 900 * MB),
            policy.old(10 * MB, 901 * MB),
        ];
        policy.full_done(20 * MB);
        let after = [policy.old(65 * MB, 100 * MB), policy.old(10 * MB, 193 * MB)];
        assert_eq!(
            (before, after),
            (
                [Old::Keep, Old::Promote, Old::Keep, Old::Full],
                [Old::Promote, Old::Full]
            )
        );
    }
}
