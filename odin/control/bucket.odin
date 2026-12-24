package control

// Paces requests: a token for each, earned back evenly at the target's rate.
Rate_Bucket :: struct {
	// In thousandths, so that a slow rate earns smoothly.
	milli_tokens:    u64,
	rate_per_min:    u32,
	refilled_at_ms:  u64,
	// Nothing is earned before then: the resource's window ran out.
	paused_until_ms: u64,
}

// Starts full.
make_bucket :: proc(rate_per_min: u32, now_ms: u64) -> Rate_Bucket {
	return {
		milli_tokens = capacity(rate_per_min),
		rate_per_min = rate_per_min,
		refilled_at_ms = now_ms,
	}
}

// A tenth of a minute's requests at once, and at least one.
@(private = "file")
capacity :: proc(rate_per_min: u32) -> u64 {
	return u64(max(rate_per_min / 10, 1)) * 1000
}

@(private = "file")
refill :: proc(bucket: ^Rate_Bucket, now_ms: u64) {
	from := max(bucket.paused_until_ms, bucket.refilled_at_ms)
	if now_ms > from {
		earned := u128(now_ms - from) * u128(bucket.rate_per_min) / 60
		full := u128(capacity(bucket.rate_per_min))
		bucket.milli_tokens = u64(min(u128(bucket.milli_tokens) + earned, full))
		bucket.paused_until_ms = 0
	}
	bucket.refilled_at_ms = max(now_ms, bucket.refilled_at_ms)
}

// Changes the rate and keeps what was earned.
set_rate :: proc(bucket: ^Rate_Bucket, rate_per_min: u32, now_ms: u64) {
	refill(bucket, now_ms)
	bucket.rate_per_min = rate_per_min
	bucket.milli_tokens = min(bucket.milli_tokens, capacity(rate_per_min))
}

// Takes the resource's word for how many requests are left, less those already
// admitted. With none left nothing is earned until its window starts again.
sync_bucket :: proc(bucket: ^Rate_Bucket, available: u64, reset_ms: Maybe(u64), now_ms: u64) {
	refill(bucket, now_ms)
	bucket.milli_tokens = u64(min(u128(bucket.milli_tokens), u128(available) * 1000))
	if reset, is_known := reset_ms.?; is_known && available == 0 {
		bucket.paused_until_ms = saturating_add(now_ms, reset)
	}
}

// Takes a token; without one, says how many milliseconds until there is.
take_token :: proc(bucket: ^Rate_Bucket, now_ms: u64) -> (wait_ms: u64, taken: bool) {
	refill(bucket, now_ms)
	if bucket.milli_tokens >= 1000 {
		bucket.milli_tokens -= 1000
		return 0, true
	}
	missing := (1000 - bucket.milli_tokens) * 60
	rate := u64(max(bucket.rate_per_min, 1))
	paused := saturating_sub(bucket.paused_until_ms, now_ms)
	return paused + (missing + rate - 1) / rate, false
}
