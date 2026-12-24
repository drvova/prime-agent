/*
How much of a shared resource to use at once, learned from how it answers.

A `Controller` turns what happened to finished work into a `Target`. Room to
spare raises the target one step at a time, up to what it learned the resource
bears; a refusal, or answers that keep getting slower, cut it to a share of
itself. What it learned grows old, so it tries again above it.

Nothing here sleeps, locks or reads a clock: every call is given the time in
milliseconds. A host keeps one controller for each resource with limits of its
own, admits work while fewer than `target.concurrency` are running, a
`Rate_Bucket` has a token and `target.blocked_until_ms` is past, in the order of
`service_deadline`, and reports each result.

`Depth` is the same idea for how deep sessions may spawn sessions.
*/
package control

import "pa:wire"

// Who waits. Earlier ones are served first, unless a later one waited long.
Priority :: enum {
	// The turn the user is waiting on.
	Foreground,
	Subagent,
	// Titles, summaries, side questions.
	Helper,
	// Scheduled jobs and whatever else nobody watches.
	Background,
}

// A waiter is served before every one with a later deadline. A less urgent one
// so gives up a head start, never its turn.
service_deadline :: proc(priority: Priority, enqueued_at_ms: u64) -> u64 {
	HEAD_START_MS := [Priority]u64 {
		.Foreground = 0,
		.Subagent   = 2_000,
		.Helper     = 5_000,
		.Background = 15_000,
	}
	return saturating_add(enqueued_at_ms, HEAD_START_MS[priority])
}

Outcome :: enum {
	Success,
	// Refused for asking too often.
	Throttled,
	// Refused because the resource has too much to do.
	Overloaded,
	// Failed, for a reason that says nothing of capacity.
	Failed,
}

// What a resource said of one of its limits.
Limit_Window :: struct {
	limit:     Maybe(u64) `wire:",nullable"`,
	remaining: Maybe(u64) `wire:",nullable"`,
	reset_ms:  Maybe(u64) `wire:"reset_ms,nullable"`,
}

is_reported :: proc(window: Limit_Window) -> bool {
	return window != {}
}

Limit_Report :: struct {
	requests:       Limit_Window,
	tokens:         Limit_Window,
	// How long it asked to be left alone.
	retry_after_ms: Maybe(u64) `wire:"retry_after_ms,nullable"`,
}

Observation :: struct {
	outcome:    Outcome,
	// Until the first useful byte.
	latency_ms: Maybe(u64) `wire:"latency_ms,nullable"`,
	limits:     Limit_Report,
}

Adjust_Reason :: enum {
	Initial,
	Restored,
	Headroom,
	Limit_Reported,
	Throttled,
	Overloaded,
	Latency_Rise,
	// What was learned grew old.
	Decay,
}

// Percentages are whole, so the same observations give the same decisions.
Config :: struct {
	initial_concurrency:   u32,
	min_concurrency:       u32,
	max_concurrency:       u32,
	initial_rate_per_min:  u32,
	min_rate_per_min:      u32,
	max_rate_per_min:      u32,
	rate_step_per_min:     u32,
	// The share kept after a refusal, and after answers got slower.
	decrease_keep_pct:     u32,
	latency_keep_pct:      u32,
	// Slower is this share of the usual, so many times in a row.
	latency_rise_pct:      u32,
	latency_rise_samples:  u32,
	// The share of a limit that must be left for there to be room to spare.
	headroom_pct:          u32,
	// Refusals closer together than this are one.
	decrease_spacing_ms:   u64,
	ceiling_ttl_ms:        u64,
}

Target :: struct {
	concurrency:      u32,
	rate_per_min:     u32,
	blocked_until_ms: Maybe(u64) `wire:",nullable"`,
	reason:           Adjust_Reason,
}

// What is kept for the next process.
Learned :: struct {
	concurrency:         u32,
	rate_per_min:        u32,
	// Where the resource last refused.
	concurrency_ceiling: Maybe(u32) `wire:",nullable"`,
	// The limit it stated, or the rate at which it last refused.
	rate_ceiling:        Maybe(u32) `wire:",nullable"`,
	ceiling_set_at_ms:   Maybe(u64) `wire:",nullable"`,
	reason:              Adjust_Reason,
	updated_at_ms:       u64,
}

Controller :: struct {
	config:                 Config,
	learned:                Learned,
	blocked_until_ms:       Maybe(u64),
	last_decrease_at_ms:    Maybe(u64),
	successes_since_change: u32,
	latency_baseline_ms:    Maybe(u64),
	latency_rise_streak:    u32,
}

make_controller :: proc(config: Config, now_ms: u64) -> Controller {
	return {
		config = config,
		learned = {
			concurrency = config.initial_concurrency,
			rate_per_min = config.initial_rate_per_min,
			reason = .Initial,
			updated_at_ms = now_ms,
		},
	}
}

// Goes on from what an earlier process learned, within `config`'s bounds.
restore_controller :: proc(config: Config, learned: Learned, now_ms: u64) -> Controller {
	restored := learned
	restored.concurrency = clamp(
		learned.concurrency,
		config.min_concurrency,
		config.max_concurrency,
	)
	restored.rate_per_min = clamp(
		learned.rate_per_min,
		config.min_rate_per_min,
		config.max_rate_per_min,
	)
	restored.reason = .Restored
	restored.updated_at_ms = now_ms
	return {config = config, learned = restored}
}

target :: proc(controller: Controller) -> Target {
	return {
		concurrency = controller.learned.concurrency,
		rate_per_min = controller.learned.rate_per_min,
		blocked_until_ms = controller.blocked_until_ms,
		reason = controller.learned.reason,
	}
}

observe :: proc(c: ^Controller, observation: Observation, now_ms: u64) -> Target {
	forget_old_ceilings(c, now_ms)
	if wait, asked := observation.limits.retry_after_ms.?; asked {
		until := saturating_add(now_ms, wait)
		c.blocked_until_ms = max(c.blocked_until_ms.? or_else 0, until)
	}
	if limit, stated := observation.limits.requests.limit.?; stated {
		follow_stated_limit(c, limit, now_ms)
	}
	switch observation.outcome {
	case .Throttled:
		decrease(c, .Throttled, now_ms)
	case .Overloaded:
		decrease(c, .Overloaded, now_ms)
	case .Success:
		succeed(c, observation, now_ms)
	case .Failed:
	}
	return target(c^)
}

@(private = "file")
adjusted :: proc(c: ^Controller, reason: Adjust_Reason, now_ms: u64) {
	c.learned.reason = reason
	c.learned.updated_at_ms = now_ms
}

// The rate becomes the limit the resource states, unless it refused lately: then
// the limit only bounds the rate, which climbs back to it.
@(private = "file")
follow_stated_limit :: proc(c: ^Controller, stated: u64, now_ms: u64) {
	low, high := u64(c.config.min_rate_per_min), u64(c.config.max_rate_per_min)
	limit := u32(clamp(stated, low, high))
	rate := limit
	if c.learned.ceiling_set_at_ms != nil {
		rate = min(limit, c.learned.rate_per_min)
	}
	if c.learned.rate_ceiling == limit && c.learned.rate_per_min == rate {
		return
	}
	c.learned.rate_ceiling = limit
	c.learned.rate_per_min = rate
	adjusted(c, .Limit_Reported, now_ms)
}

@(private = "file")
decrease :: proc(c: ^Controller, reason: Adjust_Reason, now_ms: u64) {
	c.successes_since_change = 0
	c.latency_rise_streak = 0
	last, has_last := c.last_decrease_at_ms.?
	if has_last && saturating_sub(now_ms, last) < c.config.decrease_spacing_ms {
		return
	}
	c.last_decrease_at_ms = now_ms
	learned := &c.learned
	rate := learned.rate_per_min
	learned.concurrency_ceiling = learned.concurrency
	learned.rate_ceiling = min(learned.rate_ceiling.? or_else rate, rate)
	learned.ceiling_set_at_ms = now_ms
	keep := c.config.decrease_keep_pct
	learned.concurrency = max(share(learned.concurrency, keep), c.config.min_concurrency)
	learned.rate_per_min = max(share(rate, keep), c.config.min_rate_per_min)
	adjusted(c, reason, now_ms)
}

@(private = "file")
succeed :: proc(c: ^Controller, observation: Observation, now_ms: u64) {
	learned := &c.learned
	if sample, timed := observation.latency_ms.?; timed && keeps_rising(c, sample) {
		c.latency_rise_streak = 0
		c.successes_since_change = 0
		lowered := max(
			share(learned.concurrency, c.config.latency_keep_pct),
			c.config.min_concurrency,
		)
		if lowered < learned.concurrency {
			learned.concurrency_ceiling = learned.concurrency
			learned.ceiling_set_at_ms = now_ms
			learned.concurrency = lowered
			adjusted(c, .Latency_Rise, now_ms)
		}
		return
	}
	if !has_room(observation.limits.requests, c.config.headroom_pct) ||
	   !has_room(observation.limits.tokens, c.config.headroom_pct) {
		return
	}
	// A step takes as many successes as there is work at once.
	c.successes_since_change += 1
	if c.successes_since_change < learned.concurrency {
		return
	}
	c.successes_since_change = 0
	most := c.config.max_concurrency
	most = min(learned.concurrency_ceiling.? or_else most, most)
	concurrency := max(min(learned.concurrency + 1, most), learned.concurrency)
	fastest := c.config.max_rate_per_min
	fastest = min(learned.rate_ceiling.? or_else fastest, fastest)
	step := u64(learned.rate_per_min) + u64(c.config.rate_step_per_min)
	rate := max(u32(min(step, u64(fastest))), learned.rate_per_min)
	if concurrency != learned.concurrency || rate != learned.rate_per_min {
		learned.concurrency = concurrency
		learned.rate_per_min = rate
		adjusted(c, .Headroom, now_ms)
	}
}

// Whether `sample` is the last of enough slow ones in a row. The usual latency
// is a running average of those that were not slow.
@(private = "file")
keeps_rising :: proc(c: ^Controller, sample: u64) -> bool {
	baseline, has_baseline := c.latency_baseline_ms.?
	if !has_baseline {
		c.latency_baseline_ms = sample
		return false
	}
	if u128(sample) * 100 > u128(baseline) * u128(c.config.latency_rise_pct) {
		c.latency_rise_streak += 1
		return c.latency_rise_streak >= c.config.latency_rise_samples
	}
	c.latency_rise_streak = 0
	c.latency_baseline_ms = u64((u128(baseline) * 7 + u128(sample)) / 8)
	return false
}

@(private = "file")
forget_old_ceilings :: proc(c: ^Controller, now_ms: u64) {
	set_at, is_set := c.learned.ceiling_set_at_ms.?
	if !is_set || saturating_sub(now_ms, set_at) < c.config.ceiling_ttl_ms {
		return
	}
	c.learned.concurrency_ceiling = nil
	c.learned.rate_ceiling = nil
	c.learned.ceiling_set_at_ms = nil
	adjusted(c, .Decay, now_ms)
}

@(private = "file")
has_room :: proc(window: Limit_Window, headroom_pct: u32) -> bool {
	limit, has_limit := window.limit.?
	remaining, has_remaining := window.remaining.?
	if !has_limit || !has_remaining || limit == 0 {
		return true
	}
	return u128(remaining) * 100 >= u128(limit) * u128(headroom_pct)
}

@(private = "file")
share :: proc(value, keep_pct: u32) -> u32 {
	return u32(min(u64(value) * u64(keep_pct) / 100, u64(max(u32))))
}

@(private)
saturating_add :: proc(a, b: u64) -> u64 {
	return a + b if b <= max(u64) - a else max(u64)
}

@(private)
saturating_sub :: proc(a, b: u64) -> u64 {
	return a - b if b < a else 0
}

@(init, private)
declare_rules :: proc "contextless" () {
	wire.declare(Adjust_Reason, {spelling = .Snake})
}
