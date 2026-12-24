package providers

import "core:math"
import "core:strings"

import "pa:ai"

// What Anthropic charges for a prompt it keeps, as a multiple of the price of input: to
// read it, and to write it for five minutes or an hour.
CACHE_READ_PRICE :: 0.1
SHORT_CACHE_WRITE_PRICE :: 1.25
LONG_CACHE_WRITE_PRICE :: 2.0

// How many tokens a reply wrote to the cache for how long.
Cache_Creation :: struct {
	ephemeral_5m_input_tokens: u64 `wire:"ephemeral_5m_input_tokens,optional"`,
	ephemeral_1h_input_tokens: u64 `wire:"ephemeral_1h_input_tokens,optional"`,
}

// Whether the model is Anthropic's at Anthropic's price for the cache.
has_standard_cache_prices :: proc(model: ai.Model) -> bool {
	id := strings.to_lower(model.id, context.temp_allocator)
	if model.provider != "anthropic" && !strings.has_prefix(id, "anthropic/") && !strings.has_prefix(id, "claude-") {
		return false
	}
	expected := f64(model.cost.input) * SHORT_CACHE_WRITE_PRICE
	actual := f64(model.cost.cache_write)
	return abs(actual - expected) <= math.F64_EPSILON * max(1, actual, expected)
}

cache_prices :: proc(input_price: f64, retention: ai.Cache_Retention) -> (read, write: f64) {
	write = LONG_CACHE_WRITE_PRICE if retention == .Long else SHORT_CACHE_WRITE_PRICE
	return input_price * CACHE_READ_PRICE, input_price * write
}

// The price of the tokens `written` to the cache, whose lifetimes may differ; as
// `cache_prices` has it when the reply does not say.
cache_write_price :: proc(input_price: f64, retention: ai.Cache_Retention, written: Maybe(Cache_Creation)) -> f64 {
	creation := written.? or_else {}
	short, long := f64(creation.ephemeral_5m_input_tokens), f64(creation.ephemeral_1h_input_tokens)
	if short + long == 0 {
		_, price := cache_prices(input_price, retention)
		return price
	}
	return input_price * (short * SHORT_CACHE_WRITE_PRICE + long * LONG_CACHE_WRITE_PRICE) / (short + long)
}
