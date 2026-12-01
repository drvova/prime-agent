//! When the shared heap is collected, and how much of it: the policy behind the runtime's
//! collect-request handler (`src/runtime.ss`).
//!
//! Every session's cells share one Chez heap, and Chez's collector stops every active thread
//! while it runs, so a collection's pause is every running cell's pause. A pause costs about
//! the live data in the generations it collects. Chez's own handler (`(collect)`) collects
//! generation `g` every `4^g` trips and the oldest generation whenever the whole heap doubled
//! since the last full collection, garbage included. A session holding a large live set then
//! has it traced again on each step of its way to the oldest generation, and again whenever
//! another session's garbage doubles the heap: hundreds of milliseconds each time, in every
//! other session's cells.
//!
//! This policy keeps each pause about the size of recent allocation instead of the heap's:
//!
//! - Collections trip every [`TRIP_BYTES`]. The young generations (`0` to
//!   `MAX_GENERATION - 1`) age as Chez's do: generation `g` is collected, into `g + 1`, every
//!   `RADIX^g` trips.
//! - Once the young generations hold [`TENURE_BYTES`], everything young is moved to the oldest
//!   generation in one collection, so a large live set is traced once on its way there, not
//!   once per generation.
//! - The oldest generation is collected (a major collection, the only one that traces the
//!   old live set) only when it has grown: by more than the larger of [`OLD_FLOOR_BYTES`] and
//!   what it held after the last major collection plus what tenuring moved in since (which was
//!   live when it moved), or past [`HARD_FACTOR`] times what it held then. So old garbage is at
//!   most about the old live data, and the oldest generation at most [`HARD_FACTOR`] times its
//!   live data: memory stays bounded however the live set changes.
//!
//! The runtime still makes the heap cap's full collection whenever the heap is over the cap.

use std::ffi::c_int;
use std::sync::{Mutex, PoisonError};

/// Bytes allocated between collections (Chez's `collect-trip-bytes`; its default is 8 MiB).
/// A larger trip lets more short-lived data die before a collection copies it.
pub(crate) const TRIP_BYTES: usize = 32 * MIB;

/// The oldest generation (Chez's `collect-maximum-generation`, its default).
pub(crate) const MAX_GENERATION: u8 = 4;

/// Young generation `g` is collected every `RADIX^g` trips (Chez's
/// `collect-generation-radix`, its default).
const RADIX: u64 = 4;

/// Young data at which everything young is moved to the oldest generation at once.
const TENURE_BYTES: u64 = 64 * MIB as u64;

/// The oldest generation's growth below which no major collection is made.
const OLD_FLOOR_BYTES: u64 = 64 * MIB as u64;

/// The most the oldest generation may hold, as a multiple of what it held after the last
/// major collection (or [`OLD_FLOOR_BYTES`], when that is more).
const HARD_FACTOR: u64 = 4;

const MIB: usize = 1024 * 1024;

/// What to collect at a trip, before any major collection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Young {
    /// Collect generations `0..=g`, each into the next.
    Age(u8),
    /// Collect every young generation into the oldest.
    Tenure,
}

/// The policy's state across collections. Collections are serialized (one thread collects
/// while every other active thread waits), so one instance serves the process.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Policy {
    /// Collections tripped so far.
    trips: u64,
    /// Bytes in the oldest generation after the last major collection.
    old_live: u64,
    /// Bytes tenuring moved into the oldest generation since the last major collection.
    tenured: u64,
    /// The oldest generation's bytes before a tenuring collection still being made.
    tenuring_from: Option<u64>,
}

impl Policy {
    const fn new() -> Self {
        Self {
            trips: 0,
            old_live: 0,
            tenured: 0,
            tenuring_from: None,
        }
    }

    /// The collection to make at a trip, given the bytes in the young generations (`1` and
    /// up; generation 0 is collected every time) and in the oldest.
    pub(crate) fn young(&mut self, young_bytes: u64, old_bytes: u64) -> Young {
        self.trips += 1;
        if young_bytes >= TENURE_BYTES {
            self.tenuring_from = Some(old_bytes);
            return Young::Tenure;
        }
        let generation = (1..MAX_GENERATION)
            .rev()
            .find(|&g| self.trips.is_multiple_of(RADIX.pow(u32::from(g))))
            .unwrap_or(0);
        Young::Age(generation)
    }

    /// Whether a major collection is due after the trip's collection left `old_bytes` in the
    /// oldest generation.
    pub(crate) fn major_due(&mut self, old_bytes: u64) -> bool {
        if let Some(before) = self.tenuring_from.take() {
            self.tenured += old_bytes.saturating_sub(before);
        }
        let presumed_live = self.old_live + self.tenured;
        let grown = old_bytes.saturating_sub(presumed_live) > presumed_live.max(OLD_FLOOR_BYTES);
        let over = old_bytes > HARD_FACTOR * self.old_live.max(OLD_FLOOR_BYTES);
        grown || over
    }

    /// Records a major collection (the policy's or any other) that left `old_bytes` in the
    /// oldest generation.
    pub(crate) fn major_done(&mut self, old_bytes: u64) {
        self.old_live = old_bytes;
        self.tenured = 0;
    }
}

static POLICY: Mutex<Policy> = Mutex::new(Policy::new());

fn with_policy<T>(f: impl FnOnce(&mut Policy) -> T) -> T {
    f(&mut POLICY.lock().unwrap_or_else(PoisonError::into_inner))
}

/// `pa_chez_collect_young`: the generation to collect at this trip, `-1` to tenure.
pub(crate) extern "C" fn young(young_bytes: usize, old_bytes: usize) -> isize {
    match with_policy(|policy| policy.young(young_bytes as u64, old_bytes as u64)) {
        Young::Age(generation) => isize::from(generation),
        Young::Tenure => -1,
    }
}

/// `pa_chez_collect_major_due`: 1 when a major collection is due.
pub(crate) extern "C" fn major_due(old_bytes: usize) -> c_int {
    c_int::from(with_policy(|policy| policy.major_due(old_bytes as u64)))
}

/// `pa_chez_collect_major_done`: records a major collection.
pub(crate) extern "C" fn major_done(old_bytes: usize) {
    with_policy(|policy| policy.major_done(old_bytes as u64));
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

    /// Young generations age on Chez's schedule: generation `g` every `4^g` trips.
    #[test]
    fn young_generations_age_every_radix_power_of_trips() {
        let mut policy = Policy::new();
        let collected: Vec<Young> = (0..64).map(|_| policy.young(0, 0)).collect();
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

    /// A large young set moves to the oldest generation at once, and what it moved counts as
    /// live: no major collection follows to trace it again.
    #[test]
    fn a_large_young_set_is_tenured_without_a_major_collection() {
        let mut policy = Policy::new();
        policy.major_done(20 * MB);
        let decisions = [
            (
                policy.young(TENURE_BYTES - 1, 20 * MB),
                policy.major_due(20 * MB),
            ),
            (
                policy.young(TENURE_BYTES, 20 * MB),
                policy.major_due(220 * MB),
            ),
            (policy.young(10 * MB, 220 * MB), policy.major_due(220 * MB)),
        ];
        assert_eq!(
            decisions,
            [
                (Young::Age(0), false),
                (Young::Tenure, false),
                (Young::Age(0), false),
            ]
        );
    }

    /// Growth that ageing promotes into the oldest generation makes a major collection due
    /// once it exceeds the old live data (or the floor), and the major resets the account.
    #[test]
    fn promoted_growth_past_the_old_live_data_makes_a_major_due() {
        let mut policy = Policy::new();
        policy.major_done(100 * MB);
        let due = [
            policy.major_due(100 * MB + 100 * MB),
            policy.major_due(100 * MB + 101 * MB),
        ];
        policy.major_done(150 * MB);
        assert_eq!(
            (due, policy.major_due(250 * MB), policy.major_due(301 * MB)),
            ([false, true], false, true)
        );
    }

    /// Tenured data counts as live only up to a bound: the oldest generation never holds more
    /// than `HARD_FACTOR` times its live data (or the floor) without a major collection.
    #[test]
    fn repeated_tenuring_is_bounded_by_a_major_collection() {
        let mut policy = Policy::new();
        policy.major_done(10 * MB);
        let mut old = 10 * MB;
        let mut due = Vec::new();
        for _ in 0..4 {
            assert_eq!(policy.young(TENURE_BYTES, old), Young::Tenure);
            old += 70 * MB;
            due.push(policy.major_due(old));
        }
        assert_eq!(due, [false, false, false, true]);
    }
}
