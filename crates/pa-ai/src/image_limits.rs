//! What a provider accepts of a request's images, and what each image costs it in tokens.
//!
//! The limits are per API family ([`KnownApi`]), from each provider's published documentation
//! (December 2026), and conservative where the documentation leaves room: sizes are compared on
//! the base64 text a request carries, which is a third larger than the image itself, and the
//! request-wide image budget keeps about a fifth of the documented request size for the text. An
//! API this crate does not know, and the OpenAI-compatible completions API (which fronts any
//! backend), get the [`OPENAI_COMPATIBLE`] limits: those of the strictest hosted provider.
//!
//! The session layer replaces the images a request cannot carry with a short placeholder in the
//! request it sends, and sizes the ones it keeps with [`image_tokens`].

use pa_types::ai::KnownApi;

const MB: usize = 1_000_000;
const MIB: usize = 1 << 20;

/// What one request may carry of its images.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ImageLimits {
    /// The most images one request carries.
    pub max_images: usize,
    /// The largest image, in base64 bytes.
    pub max_image_bytes: usize,
    /// The most base64 bytes of images one request carries.
    pub max_request_image_bytes: usize,
}

/// Anthropic Messages API: 100 images per request, 5 MB per image, 32 MB per request
/// (<https://docs.anthropic.com/en/docs/build-with-claude/vision>,
/// <https://docs.anthropic.com/en/api/overview#request-size-limits>).
const ANTHROPIC: ImageLimits = ImageLimits {
    max_images: 100,
    max_image_bytes: 5 * MB,
    max_request_image_bytes: 24 * MIB,
};

/// Bedrock Converse: 20 images per message, 3.75 MB each
/// (<https://docs.aws.amazon.com/bedrock/latest/APIReference/API_runtime_ImageBlock.html>); no
/// request-wide figure is published, so the 20 images at their cap.
const BEDROCK: ImageLimits = ImageLimits {
    max_images: 20,
    max_image_bytes: 3_750_000,
    max_request_image_bytes: 20 * 3_750_000,
};

/// The `OpenAI` Responses API (and Azure, and Codex on the same API): 500 images and 50 MB per request
/// (<https://platform.openai.com/docs/guides/images-vision>), 20 MB per image.
const OPENAI: ImageLimits = ImageLimits {
    max_images: 500,
    max_image_bytes: 20 * MB,
    max_request_image_bytes: 40 * MIB,
};

/// Gemini on the Gemini API and Vertex: 3,000 images per prompt on Vertex (3,600 on the Gemini
/// API), 7 MB per inline image on Vertex, 20 MB of inline data per request
/// (<https://cloud.google.com/vertex-ai/generative-ai/docs/multimodal/image-understanding>,
/// <https://ai.google.dev/gemini-api/docs/image-understanding>).
const GOOGLE: ImageLimits = ImageLimits {
    max_images: 3_000,
    max_image_bytes: 7 * MB,
    max_request_image_bytes: 16 * MIB,
};

/// Mistral: 8 images per request, 10 MB each
/// (<https://docs.mistral.ai/capabilities/vision/>).
const MISTRAL: ImageLimits = ImageLimits {
    max_images: 8,
    max_image_bytes: 10 * MB,
    max_request_image_bytes: 8 * 10 * MB,
};

/// Any OpenAI-compatible backend and any API this crate does not know: the strictest hosted
/// figures above (Bedrock's 20 images, Anthropic's 5 MB per image, Gemini's 20 MB request).
pub const OPENAI_COMPATIBLE: ImageLimits = ImageLimits {
    max_images: 20,
    max_image_bytes: 5 * MB,
    max_request_image_bytes: 16 * MIB,
};

/// The image limits of a request over `api` (a model's `api`).
#[must_use]
pub fn image_limits(api: &str) -> ImageLimits {
    match known_api(api) {
        Some(KnownApi::AnthropicMessages) => ANTHROPIC,
        Some(KnownApi::BedrockConverseStream) => BEDROCK,
        Some(
            KnownApi::OpenaiResponses
            | KnownApi::AzureOpenaiResponses
            | KnownApi::OpenaiCodexResponses,
        ) => OPENAI,
        Some(KnownApi::GoogleGenerativeAi | KnownApi::GoogleVertex) => GOOGLE,
        Some(KnownApi::MistralConversations) => MISTRAL,
        Some(KnownApi::OpenaiCompletions) | None => OPENAI_COMPATIBLE,
    }
}

/// What an image costs when its size is unknown, or on an API whose formula is not published:
/// about the most a Claude image costs (a 1.15 megapixel image is 1,534 tokens).
pub const UNSIZED_IMAGE_TOKENS: u64 = 1_600;

/// The input tokens a `width` x `height` image costs a request over `api`, by the provider's
/// published formula:
///
/// - Anthropic and Bedrock: scaled to a long edge of 1,568 pixels and 1.15 megapixels, then
///   `width * height / 750`.
/// - `OpenAI` (high detail): fitted into 2,048 x 2,048, its short side scaled to 768, then 170 per
///   512-pixel tile plus 85.
/// - Gemini: 258 for an image within 384 x 384, else 258 per 768-pixel tile.
/// - Mistral: fitted into 1,024 x 1,024, one token per 16-pixel patch plus one per patch row.
/// - Anything else: [`UNSIZED_IMAGE_TOKENS`].
#[must_use]
pub fn image_tokens(api: &str, width: u32, height: u32) -> u64 {
    let (width, height) = (u64::from(width.max(1)), u64::from(height.max(1)));
    match known_api(api) {
        Some(KnownApi::AnthropicMessages | KnownApi::BedrockConverseStream) => {
            let (width, height) = fit_long_edge(width, height, 1_568);
            (width * height).min(1_150_000).div_ceil(750)
        }
        Some(
            KnownApi::OpenaiResponses
            | KnownApi::AzureOpenaiResponses
            | KnownApi::OpenaiCodexResponses,
        ) => {
            let (width, height) = fit_long_edge(width, height, 2_048);
            let short = width.min(height);
            let (width, height) = if short > 768 {
                (width * 768 / short, height * 768 / short)
            } else {
                (width, height)
            };
            85 + 170 * width.div_ceil(512) * height.div_ceil(512)
        }
        Some(KnownApi::GoogleGenerativeAi | KnownApi::GoogleVertex) => {
            if width <= 384 && height <= 384 {
                258
            } else {
                258 * width.div_ceil(768) * height.div_ceil(768)
            }
        }
        Some(KnownApi::MistralConversations) => {
            let (width, height) = fit_long_edge(width, height, 1_024);
            let rows = height.div_ceil(16);
            width.div_ceil(16) * rows + rows
        }
        Some(KnownApi::OpenaiCompletions) | None => UNSIZED_IMAGE_TOKENS,
    }
}

/// `api`, when this crate knows it.
fn known_api(api: &str) -> Option<KnownApi> {
    serde_json::from_value(serde_json::Value::String(api.to_string())).ok()
}

/// `width` x `height` scaled down, keeping its aspect, so its long edge is at most `edge`.
fn fit_long_edge(width: u64, height: u64, edge: u64) -> (u64, u64) {
    let long = width.max(height);
    if long <= edge {
        return (width, height);
    }
    ((width * edge / long).max(1), (height * edge / long).max(1))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Each API family gets its own limits and its own formula; the same 1000 x 1000 image costs
    /// what each provider's documentation says.
    #[test]
    fn each_api_family_has_its_limits_and_formula() {
        assert_eq!(
            [
                "anthropic-messages",
                "openai-responses",
                "google-generative-ai",
                "openai-completions",
            ]
            .map(|api| (image_limits(api).max_images, image_tokens(api, 1000, 1000))),
            [
                // 1,000,000 pixels / 750.
                (100, 1_334),
                // Short side to 768: 768 x 768 is 2 x 2 tiles.
                (500, 85 + 170 * 4),
                // 2 x 2 tiles of 768.
                (3_000, 258 * 4),
                (20, UNSIZED_IMAGE_TOKENS),
            ]
        );
    }
}
