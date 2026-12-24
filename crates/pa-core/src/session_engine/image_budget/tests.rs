use pa_agent::types::{ImageContent as LoopImage, ToolResultMessage};

use super::*;
use crate::session_engine::compaction::{estimate_context_tokens, ImageCosting};

fn screenshot(call: usize, content: ToolResultContent) -> AgentMessage {
    AgentMessage::Standard(Message::ToolResult(ToolResultMessage {
        tool_call_id: format!("call-{call}"),
        tool_name: "eval".to_string(),
        content: vec![content],
        details: None,
        is_error: false,
        timestamp: 0,
    }))
}

/// Five screenshots against `images.maxInContext` 3: the request sends the newest three and a
/// placeholder for each older one; the history the loop handed the view is not touched.
#[tokio::test]
async fn the_request_keeps_the_newest_images_and_the_transcript_keeps_all() {
    let image = |n: usize| {
        ToolResultContent::Image(LoopImage {
            data: format!("aW1hZ2Ug{n}"),
            mime_type: "image/png".to_string(),
        })
    };
    let history: Vec<AgentMessage> = (0..5).map(|n| screenshot(n, image(n))).collect();
    let evicted = Arc::new(std::sync::Mutex::new(Vec::new()));
    let seen = Arc::clone(&evicted);
    let transform = view(
        Arc::new(|messages, _| Box::pin(async move { Ok(messages) })),
        model_probe(
            Arc::default(),
            RequestModel {
                api: "anthropic-messages".to_string(),
                context_window: 200_000,
            },
        ),
        Some(3),
        Some(Arc::new(move |count| seen.lock().unwrap().push(count))),
    );
    let request = transform(history.clone(), pa_agent::abort::AbortSignal::never())
        .await
        .expect("the view");
    let placeholder = ToolResultContent::text(
        "[image omitted from this request: among the oldest past this model's budget of 3 images; it is still in the transcript]",
    );
    let expected: Vec<AgentMessage> = vec![
        screenshot(0, placeholder.clone()),
        screenshot(1, placeholder),
        screenshot(2, image(2)),
        screenshot(3, image(3)),
        screenshot(4, image(4)),
    ];
    assert_eq!(
        (request, evicted.lock().unwrap().clone(), history),
        (
            expected,
            vec![2],
            (0..5).map(|n| screenshot(n, image(n))).collect()
        )
    );
}

/// The provider's own count applies with no setting: 25 images fit Anthropic's 100, while
/// Bedrock's 20 drops the oldest in steps of two (six, leaving nineteen).
#[test]
fn each_provider_applies_its_own_image_count() {
    let sent = |api: &str| {
        ImageBudget::new(api, None)
            .plan(&[1_000; 25])
            .into_iter()
            .filter(|fate| *fate == ImageFate::Sent)
            .count()
    };
    assert_eq!(
        (sent("anthropic-messages"), sent("bedrock-converse-stream")),
        (25, 19)
    );
}

/// A 1000 x 1000 image the request sends costs the estimate Anthropic's `width * height / 750`
/// on a Claude model, where a model-less estimate counts a flat 1,200.
#[test]
fn an_image_adds_the_providers_tokens_to_the_estimate() {
    let mut png = Vec::new();
    image::RgbImage::new(1_000, 1_000)
        .write_to(&mut Cursor::new(&mut png), image::ImageFormat::Png)
        .expect("encode");
    let messages = vec![SessionMessage::User(pa_types::ai::UserMessage {
        content: SessionContent::Blocks(vec![UserContentBlock::Image(ImageContent {
            data: base64::engine::general_purpose::STANDARD.encode(png),
            mime_type: "image/png".to_string(),
            rest: pa_types::JsonMap::default(),
        })]),
        timestamp: 0,
        rest: pa_types::JsonMap::default(),
    })];
    let claude =
        pa_ai::models_generated::get_model("anthropic", "claude-fable-5").expect("a Claude model");
    assert_eq!(
        (
            estimate_context_tokens(&messages, ImageCosting::Flat).tokens,
            estimate_context_tokens(
                &messages,
                ImageCosting::Request {
                    model: claude,
                    max_in_context: None,
                }
            )
            .tokens,
        ),
        (1_200, 1_334)
    );
}
