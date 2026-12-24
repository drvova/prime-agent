package chez

import "core:c"
import "core:sync"

// When the heap is collected, and how much of it.
//
// Every sandbox shares one heap, and Chez stops every thread that runs Scheme
// while it collects, for about as long as the live data of the generations it
// collects is large. Chez's own schedule traces a large live set again on each
// step to the oldest generation, and again whenever another sandbox's garbage
// doubles the heap. This one keeps a pause about the size of recent allocation:
//
// - Allocating TRIP_BYTES trips a collection. The young generations age as
//   Chez's do: `g` moves into `g + 1` every RADIX^g trips.
// - Once they hold TENURE_BYTES, all of them move to OLD in one collection, so
//   a large live set is traced once on its way there.
// - OLD moves to OLDEST once it holds more than what lives there (OLD_FLOOR at
//   least), at a trip that did not tenure, so that the two pauses never add up.
//   What was tenured and died since is reclaimed without tracing OLDEST.
// - OLDEST is collected, with everything else, once it holds HARD_FACTOR times
//   what its last collection left. This is the one long pause.
//
// `runtime.ss` asks at each trip and collects. It decides alone when the heap is
// over its cap, and when somebody else collected OLDEST: then it collects all.

@(private)
MIB :: 1 << 20

@(private)
TRIP_BYTES :: 32 * MIB // Chez's own: 8 MiB
@(private)
OLD :: 4
@(private)
OLDEST :: OLD + 1 // Chez's own: 4
@(private)
RADIX :: 4 // as Chez's
@(private)
TENURE_BYTES :: 64 * MIB
@(private)
OLD_FLOOR :: 64 * MIB
@(private)
HARD_FACTOR :: 3

@(private)
Collection_Policy :: struct {
	trips:       uint,
	// What the last collection of OLDEST left in it.
	oldest_live: uint,
	// Whether this trip's collection tenured.
	is_tenuring: bool,
}

// One thread collects at a time, while the others wait, so this needs no lock.
@(private)
policy: Collection_Policy

@(private)
TENURE :: -1

// The youngest generation that stays as it is after this trip is one above the
// answer; or TENURE. `young_bytes` is held by the generations 1 to OLD - 1.
@(private)
young_due :: proc "contextless" (policy: ^Collection_Policy, young_bytes: uint) -> int {
	policy.trips += 1
	policy.is_tenuring = young_bytes >= TENURE_BYTES
	if policy.is_tenuring {
		return TENURE
	}
	due := 0
	for every := uint(RADIX); due + 1 < OLD && policy.trips % every == 0; every *= RADIX {
		due += 1
	}
	return due
}

// The numbers are `runtime.ss`'s.
@(private)
Old_Due :: enum c.int {
	Nothing = 0,
	// OLD's survivors, into OLDEST.
	Promotion = 1,
	Everything = 2,
}

@(private)
old_due :: proc "contextless" (policy: Collection_Policy, old_bytes, oldest_bytes: uint) -> Old_Due {
	live := max(policy.oldest_live, OLD_FLOOR)
	switch {
	case oldest_bytes > HARD_FACTOR * live:
		return .Everything
	case old_bytes > live && !policy.is_tenuring:
		return .Promotion
	}
	return .Nothing
}

@(private)
collect_young :: proc "c" (young_bytes: uint) -> int {
	return young_due(&policy, young_bytes)
}

@(private)
collect_old :: proc "c" (old_bytes, oldest_bytes: uint) -> Old_Due {
	return old_due(policy, old_bytes, oldest_bytes)
}

@(private)
collect_full_done :: proc "c" (oldest_bytes: uint) {
	policy.oldest_live = oldest_bytes
}

@(private)
collect_trip_bytes :: proc "c" () -> uint {
	return TRIP_BYTES
}

@(private)
collect_max_generation :: proc "c" () -> uint {
	return OLDEST
}

// The bytes a generation holds, given Chez's count of them.
//
// Chez counts in an unsigned word, as seen from the calling thread: it subtracts
// every mark bitmap of the generation, but adds only the segments that are
// closed or this thread's own. A bitmap in another thread's open segment can
// therefore take the count of an almost empty generation below zero, which reads
// as just under 2^64 (c/alloc.c, S_compute_bytes_allocated). Such a count is 0
// here, and every answer is small enough for `runtime.ss` to add up a few.
@(private)
generation_bytes :: proc "c" (count: uint) -> uint {
	WRAPPED :: 1 << 62
	return 0 if count >= WRAPPED else count
}

@(private)
heap_cap_bytes: uint

// Stop the running cells when the heap is still over `bytes` after everything
// was collected; 0, as at first, sets no cap, and the heap grows until the
// process has no memory left. The cap holds for the process, because Chez counts
// for the process: every cell running at that moment ends with .Heap_Cap_Exceeded.
//
// It is looked at when a collection trips. One allocation that asks for more
// than there is room for is made before that, so whoever runs cells bounds those.
set_heap_cap :: proc(bytes: uint) {
	sync.atomic_store(&heap_cap_bytes, bytes)
}

@(private)
heap_cap :: proc "c" () -> uint {
	return sync.atomic_load(&heap_cap_bytes)
}
