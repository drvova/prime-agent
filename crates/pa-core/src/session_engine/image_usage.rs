//! The kernel `attach-image` function's adoption counts. Each call that attached images sends one
//! `image.attached` host request, fire-and-forget (`{"facts": ["png", "resized", ...]}`, one
//! format per image and each change made to it; a call that asked about its images or had them
//! described sends `asked` or `described` instead; the kernel never reads the reply), which this
//! handler folds into the session's `agent attached images` counters. Never a path or pixels.

use std::sync::Arc;

use serde_json::{json, Value};

use crate::kernel::shared::{host_handler, HostRequestHandlers};

/// The telemetry property each fact counts under.
fn property(fact: &str) -> Option<&'static str> {
    match fact {
        "original" => Some("image_attached_original_count"),
        "png" => Some("image_attached_png_count"),
        "jpeg" => Some("image_attached_jpeg_count"),
        "resized" => Some("image_resized_count"),
        "cropped" => Some("image_cropped_count"),
        "padded" => Some("image_padded_count"),
        "pdf_page" => Some("image_pdf_page_count"),
        "asked" => Some("image_ask_count"),
        "described" => Some("image_described_count"),
        _ => None,
    }
}

/// Observes each counted fact, by its property name (adoption telemetry).
pub(crate) type ImageObserver = Arc<dyn Fn(&'static str) + Send + Sync>;

/// Register `image.attached`. Without telemetry the observer is `None` and the request only
/// answers.
pub(crate) fn register_image_usage(
    handlers: &mut HostRequestHandlers,
    observer: Option<ImageObserver>,
) {
    handlers.register(
        "image.attached",
        host_handler(move |payload| {
            let observer = observer.clone();
            async move {
                let facts = payload
                    .data
                    .get("facts")
                    .and_then(Value::as_array)
                    .ok_or_else(|| anyhow::anyhow!("image.attached needs a list of facts"))?;
                let properties = facts
                    .iter()
                    .map(|fact| {
                        fact.as_str()
                            .and_then(property)
                            .ok_or_else(|| anyhow::anyhow!("unknown image.attached fact {fact}"))
                    })
                    .collect::<anyhow::Result<Vec<_>>>()?;
                if let Some(observer) = &observer {
                    for property in properties {
                        observer(property);
                    }
                }
                Ok(json!({}))
            }
        }),
    );
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use super::*;
    use crate::kernel::shared::HostRequestPayload;

    /// Every fact reaches the observer under its property; a list with an unknown fact is
    /// refused and counts nothing.
    #[tokio::test]
    async fn each_fact_counts_under_its_property_and_unknown_facts_are_refused() {
        let seen = Arc::new(Mutex::new(Vec::new()));
        let mut handlers = HostRequestHandlers::new();
        let sink = Arc::clone(&seen);
        register_image_usage(
            &mut handlers,
            Some(Arc::new(move |property| {
                sink.lock().unwrap().push(property);
            })),
        );
        let handler = handlers.get("image.attached").expect("registered");
        let good = handler(HostRequestPayload {
            data: json!({ "facts": ["png", "resized", "cropped", "padded", "jpeg", "original", "pdf_page"] }),
        })
        .await;
        let bad = handler(HostRequestPayload {
            data: json!({ "facts": ["png", "webp"] }),
        })
        .await;
        assert_eq!(
            (good.is_ok(), bad.is_err(), seen.lock().unwrap().clone()),
            (
                true,
                true,
                vec![
                    "image_attached_png_count",
                    "image_resized_count",
                    "image_cropped_count",
                    "image_padded_count",
                    "image_attached_jpeg_count",
                    "image_attached_original_count",
                    "image_pdf_page_count",
                ]
            )
        );
    }
}
