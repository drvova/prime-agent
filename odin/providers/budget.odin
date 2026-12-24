package providers

import "pa:ai"

// Models can say far more than a turn needs, and what is asked for is held back from
// the context.
MAX_TOKENS_CAP :: 32_000
MIN_OUTPUT_TOKENS :: 1_024
MIN_THINKING_TOKENS :: 1_024

// How long a reply a request asks for when nobody says: none for a model whose limit is
// not known, which leaves it to the provider.
default_max_tokens :: proc(model: ai.Model) -> Maybe(u64) {
	switch {
	case model.max_tokens == 0:
		return nil
	case model.max_tokens_explicit:
		return model.max_tokens
	}
	return min(model.max_tokens, MAX_TOKENS_CAP)
}

/*
Room for thinking on top of `max_tokens` for the reply, for a provider that counts them
together. `model_max` bounds both; what does not fit is taken from the thinking.
*/
room_for_thinking :: proc(
	max_tokens, model_max: u64,
	level: ai.Thinking_Level,
	budgets: ai.Thinking_Budgets,
) -> (
	total, thinking: u64,
	problem: string,
) {
	switch level {
	case .Off:
	case .Minimal:
		thinking = budgets.minimal.? or_else 1024
	case .Low:
		thinking = budgets.low.? or_else 2048
	case .Medium:
		thinking = budgets.medium.? or_else 8192
	case .High, .Xhigh, .Max:
		thinking = budgets.high.? or_else 16384
	}
	thinking = max(thinking, MIN_THINKING_TOKENS)
	total = min(max_tokens + min(thinking, max(u64) - max_tokens), model_max)
	if total <= MIN_THINKING_TOKENS {
		return 0, 0, "Budget-based thinking requires at least 1024 thinking tokens plus room for the response"
	}
	if total <= thinking {
		thinking = max(total - MIN_OUTPUT_TOKENS, MIN_THINKING_TOKENS)
	}
	return total, thinking, ""
}
