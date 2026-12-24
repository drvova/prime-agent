package ai

import "pa:wire"

PRIME_INFERENCE_PROVIDER_ID :: "prime-inference"

// The APIs the product speaks. A model may name another.
Known_Api :: enum {
	Openai_Completions,
	Mistral_Conversations,
	Openai_Responses,
	Azure_Openai_Responses,
	Openai_Codex_Responses,
	Anthropic_Messages,
	Bedrock_Converse_Stream,
	Google_Generative_Ai,
	Google_Vertex,
}

// How hard a model thinks, from not at all.
Thinking_Level :: enum {
	Off,
	Minimal,
	Low,
	Medium,
	High,
	Xhigh,
	Max,
}

// What a provider calls a level: `Null` when the model does not have it, nil
// when the catalog says nothing of it.
Level_Name :: union {
	wire.Null,
	string,
}

Thinking_Level_Map :: [Thinking_Level]Level_Name

Thinking_Budgets :: struct {
	minimal: Maybe(u64),
	low:     Maybe(u64),
	medium:  Maybe(u64),
	high:    Maybe(u64),
}

// How long a provider with explicit cache markers keeps the prompt: `Short` is
// its default, `Long` its extended lifetime, `None` places no markers.
Cache_Retention :: enum {
	None,
	Short,
	Long,
}

Transport :: enum {
	Sse,
	Websocket,
	Websocket_Cached,
	Auto,
}

Loop_Guard_Level :: enum {
	Off,
	Exact,
	Semantic,
}

Service_Tier :: enum {
	Auto,
	Default,
	Flex,
	Scale,
	Priority,
}

Provider_Response :: struct {
	status:  u16,
	headers: wire.Texts,
}

// Dollars for a million tokens.
Model_Cost :: struct {
	input:       wire.Js_Number,
	output:      wire.Js_Number,
	cache_read:  wire.Js_Number,
	cache_write: wire.Js_Number,
}

Model_Input :: enum {
	Text,
	Image,
}

// Who runs a model of the product's own provider.
Model_Serving :: enum {
	Hosted,
	Gateway,
}

Model :: struct {
	id:                  string,
	name:                string,
	api:                 string,
	provider:            string,
	base_url:            string,
	reasoning:           bool,
	thinking_level_map:  Maybe(Thinking_Level_Map),
	input:               []Model_Input,
	cost:                Model_Cost,
	context_window:      u64,
	max_tokens:          u64,
	// `max_tokens` was configured, not looked up in the catalog.
	max_tokens_explicit: bool `wire:",omit"`,
	featured:            Maybe(bool),
	serving:             Maybe(Model_Serving),
	headers:             Maybe(wire.Texts),
	compat:              Maybe(Model_Compat),
}

@(init, private)
declare_model_rules :: proc "contextless" () {
	wire.declare(Known_Api, {spelling = .Kebab})
	wire.declare(Transport, {spelling = .Kebab})
}

same_model :: proc(a, b: ^Model) -> bool {
	return a != nil && b != nil && a.id == b.id && a.provider == b.provider
}

supports_thinking :: proc(model: Model) -> bool {
	for name in model.thinking_level_map.? or_else {} {
		if _, is_named := name.(string); is_named {
			return true
		}
	}
	return model.reasoning
}

// The highest two levels are only there when the catalog names them.
supported_thinking_levels :: proc(model: Model) -> (levels: bit_set[Thinking_Level]) {
	if !supports_thinking(model) {
		return {.Off}
	}
	for name, level in model.thinking_level_map.? or_else {} {
		switch _ in name {
		case wire.Null:
		case string:
			levels += {level}
		case:
			if level < .Xhigh {
				levels += {level}
			}
		}
	}
	return levels
}

// `level` when the model has it, else the next higher one it has, else the next
// lower one.
clamp_thinking_level :: proc(model: Model, level: Thinking_Level) -> Thinking_Level {
	available := supported_thinking_levels(model)
	for candidate in level ..= max(Thinking_Level) {
		if candidate in available {
			return candidate
		}
	}
	#reverse for candidate in available {
		if candidate < level {
			return candidate
		}
	}
	return .Off
}

// The least a model that cannot stop thinking thinks.
minimum_reasoning :: proc(model: Model) -> (level: Thinking_Level, ok: bool) {
	level = clamp_thinking_level(model, .Off)
	return level, level != .Off
}

supports_service_tier :: proc(provider, api, model_id: string, tier: Service_Tier) -> bool {
	if tier == .Default {
		return true
	}
	if provider == "openrouter" && api == "openai-completions" {
		return tier == .Flex || tier == .Priority
	}
	is_openai := provider == "openai" && api == "openai-responses"
	is_codex := provider == "openai-codex" && api == "openai-codex-responses"
	if !is_openai && !is_codex {
		return false
	}
	is_eligible: bool
	switch model_id {
	case "gpt-5.4", "gpt-5.5", "gpt-5.6", "gpt-6-astra":
		is_eligible = true
	case:
		PREFIX :: "gpt-5.6-"
		is_eligible = len(model_id) >= len(PREFIX) && model_id[:len(PREFIX)] == PREFIX
	}
	switch tier {
	case .Default, .Auto, .Scale:
		return true
	case .Priority:
		return is_eligible
	case .Flex:
		return is_eligible && is_openai
	}
	return false
}

model_supports_service_tier :: proc(model: Model, tier: Service_Tier) -> bool {
	return supports_service_tier(model.provider, model.api, model.id, tier)
}

// `tier` when `model` has it, else `Default`; no tier stays none.
clamp_service_tier :: proc(model: ^Model, tier: Maybe(Service_Tier)) -> Maybe(Service_Tier) {
	wanted, is_set := tier.?
	if !is_set || model != nil && model_supports_service_tier(model^, wanted) {
		return tier
	}
	return .Default
}

supports_fast_mode :: proc(model: Model) -> bool {
	return model_supports_service_tier(model, .Priority)
}
