package providers

import "core:strings"
import "core:unicode"

import "pa:ai"
import "pa:json"
import "pa:text"

// How providers say that a request was too large for the model or for themselves.
@(private = "file", rodata)
CASED_PHRASES := [?]string {
	"prompt is too long", // Anthropic
	"request_too_large", // Anthropic, of the request's bytes
	"input is too long for requested model", // Bedrock
	"exceeds the context window", // OpenAI
}

// In lower case, for what is said in any.
@(private = "file", rodata)
PHRASES := [?]string {
	"input token count*exceeds the maximum", // Gemini
	"maximum prompt length is #", // xAI
	"reduce the length of the messages", // Groq
	"maximum context length is # tokens", // OpenRouter
	"exceeds the model's maximum context length", // LiteLLM
	"exceeds the limit of #", // GitHub Copilot
	"exceeds the available context size", // llama.cpp
	"greater than the context length", // LM Studio
	"context window exceeds limit", // MiniMax
	"exceeded model token limit", // Kimi
	"too large for model with # maximum context length", // Mistral
	"model_context_window_exceeded", // z.ai's stop reason
	"combined input and output tokens", // limits on both together
	"accepts at most # combined",
	"reduce the input length or requested output length",
	"prompt too long; exceeded context length", // Ollama
	"prompt too long; exceeded max context length",
	"context~length~exceeded",
	"too many tokens",
	"token limit exceeded",
	"request~body~too~large", // Go's MaxBytesReader
	"request~body~is~too~large",
	"request~entity~too~large", // nginx, express
	"request~entity~is~too~large",
	"exceeds the body size limit", // Prime Inference
	"payload too large", // HTTP's own reason
}

// What a throttled request says, though it may speak of tokens too.
@(private = "file", rodata)
THROTTLED_PHRASES := [?]string{"rate limit", "too many requests"}

text_says_overflow :: proc(said: string) -> bool {
	lower := strings.to_lower(said, context.temp_allocator)
	if strings.has_prefix(lower, "throttling error:") ||
	   strings.has_prefix(lower, "service unavailable:") ||
	   says_any(lower, THROTTLED_PHRASES[:]) {
		return false
	}
	return(
		says_any(said, CASED_PHRASES[:]) ||
		says_any(lower, PHRASES[:]) ||
		is_bare_status(lower) ||
		is_too_large_status(lower) \
	)
}

// Cerebras: `400 status code (no body)`, or 413.
@(private = "file")
is_bare_status :: proc(lower: string) -> bool {
	if !strings.has_prefix(lower, "400") && !strings.has_prefix(lower, "413") {
		return false
	}
	rest := strings.trim_left_proc(lower[3:], text.is_space)
	rest = strings.trim_left_proc(strings.trim_prefix(rest, "status code"), text.is_space)
	return strings.has_prefix(rest, "(no body)")
}

// `413 ...`, or `Mistral API error (413): ...`.
@(private = "file")
is_too_large_status :: proc(lower: string) -> bool {
	if strings.has_prefix(lower, "413") {
		rest := lower[3:]
		return rest == "" || rest[0] == ':' || text.trim(rest[:1]) == ""
	}
	name := strings.index(lower, " api error (413):")
	if name <= 0 {
		return false
	}
	for r in lower[:name] {
		if !unicode.is_letter(r) && !unicode.is_number(r) && r != '_' && r != ' ' && r != '-' {
			return false
		}
	}
	return true
}

/*
Whether a reply shows that the request did not fit the model: the provider refused it
as too large, answered though it had not room for all of it, or cut the input to leave
no room for a reply.
*/
is_context_overflow :: proc(reply: ai.Assistant_Message, context_window: Maybe(u64)) -> bool {
	switch reply.stop_reason {
	case .Error:
		// A 413 is one whatever is said with it.
		return failure_status(reply) == 413 || text_says_overflow(reply.error_message.? or_else "")
	case .Stop, .Length:
		window := context_window.? or_return
		read := reply.usage.input + reply.usage.cache_read
		if reply.stop_reason == .Stop {
			return read > window
		}
		return reply.usage.output == 0 && f64(read) >= f64(window) * 0.99
	case .Tool_Use, .Aborted:
	}
	return false
}

@(private = "file")
failure_status :: proc(reply: ai.Assistant_Message) -> u64 {
	for diagnostic in reply.diagnostics.? or_else nil {
		if diagnostic.kind == FAILURE_DIAGNOSTIC {
			details := diagnostic.details.? or_else nil
			#partial switch status in json.get(details, "status") {
			case i64:
				return u64(max(status, 0))
			}
			return 0
		}
	}
	return 0
}
