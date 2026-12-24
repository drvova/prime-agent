package providers

import "pa:ai"
import "pa:json"
import "pa:wire"

/*
What one request may carry of images, their sizes in bytes of base64: a third more
than the image itself has.

These are the providers' documented limits as of December 2026. The limit on all of a
request's images leaves about a fifth of the documented request size to its text.
*/
Image_Limits :: struct {
	count:       int,
	image_bytes: int,
	total_bytes: int,
}

@(private = "file")
MB :: 1_000_000
@(private = "file")
MIB :: 1 << 20

/*
<https://docs.anthropic.com/en/docs/build-with-claude/vision>,
<https://docs.anthropic.com/en/api/overview#request-size-limits>,
<https://docs.aws.amazon.com/bedrock/latest/APIReference/API_runtime_ImageBlock.html>,
<https://platform.openai.com/docs/guides/images-vision>,
<https://cloud.google.com/vertex-ai/generative-ai/docs/multimodal/image-understanding>,
<https://ai.google.dev/gemini-api/docs/image-understanding>,
<https://docs.mistral.ai/capabilities/vision/>
*/
@(private = "file", rodata)
IMAGE_LIMITS := [ai.Known_Api]Image_Limits {
	.Openai_Completions      = STRICTEST,
	.Mistral_Conversations   = {8, 10 * MB, 80 * MB},
	.Openai_Responses        = {500, 20 * MB, 40 * MIB},
	.Azure_Openai_Responses  = {500, 20 * MB, 40 * MIB},
	.Openai_Codex_Responses  = {500, 20 * MB, 40 * MIB},
	.Anthropic_Messages      = {100, 5 * MB, 24 * MIB},
	// No limit is published for all of a request's.
	.Bedrock_Converse_Stream = {20, 3_750_000, 75 * MB},
	.Google_Generative_Ai    = {3_000, 7 * MB, 16 * MIB},
	.Google_Vertex           = {3_000, 7 * MB, 16 * MIB},
}

// The least of the above, for an API that may have any provider behind it.
@(private = "file")
STRICTEST :: Image_Limits{20, 5 * MB, 16 * MIB}

image_limits :: proc(api: string) -> Image_Limits {
	known, is_known := known_api(api)
	return IMAGE_LIMITS[known] if is_known else STRICTEST
}

// Of an image whose size is not known, or on an API that does not say: about the most
// one costs Claude.
UNSIZED_IMAGE_TOKENS :: 1_600

// How many input tokens an image of that many pixels costs, as the provider's
// documentation counts them.
image_tokens :: proc(api: string, width, height: u32) -> u64 {
	known, is_known := known_api(api)
	if !is_known {
		return UNSIZED_IMAGE_TOKENS
	}
	w, h := u64(max(width, 1)), u64(max(height, 1))
	switch known {
	case .Anthropic_Messages, .Bedrock_Converse_Stream:
		w, h = fitted(w, h, 1_568)
		return parts(min(w * h, 1_150_000), 750)
	case .Openai_Responses, .Azure_Openai_Responses, .Openai_Codex_Responses:
		w, h = fitted(w, h, 2_048)
		if short := min(w, h); short > 768 {
			w, h = w * 768 / short, h * 768 / short
		}
		return 85 + 170 * parts(w, 512) * parts(h, 512)
	case .Google_Generative_Ai, .Google_Vertex:
		if w <= 384 && h <= 384 {
			return 258
		}
		return 258 * parts(w, 768) * parts(h, 768)
	case .Mistral_Conversations:
		w, h = fitted(w, h, 1_024)
		// One for each patch and one for each row of them.
		return (parts(w, 16) + 1) * parts(h, 16)
	case .Openai_Completions:
	}
	return UNSIZED_IMAGE_TOKENS
}

@(private = "file")
known_api :: proc(api: string) -> (known: ai.Known_Api, ok: bool) {
	ok = wire.decode(json.Value(api), &known)
	return known, ok
}

// Scaled down so that neither side is longer than `edge`.
@(private = "file")
fitted :: proc(width, height, edge: u64) -> (u64, u64) {
	long := max(width, height)
	if long <= edge {
		return width, height
	}
	return max(width * edge / long, 1), max(height * edge / long, 1)
}

// How many of `size` it takes to cover `length`.
@(private = "file")
parts :: proc(length, size: u64) -> u64 {
	return (length + size - 1) / size
}
