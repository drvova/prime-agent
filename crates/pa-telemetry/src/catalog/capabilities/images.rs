//! The `images` capability.

use super::super::{count, required, uuid, EventRule};

/// Kernel `attach-image` adoption for one session (v2), emitted at session end beside `agent
/// session ended` only when the session attached an image or left one out of a request: images
/// sent as their file is, as PNG and as JPEG, those resized, cropped (`#:crop`) and padded to
/// the minimum size, and the PDF pages rendered (`#:pages`); and the images requests left out for
/// the provider's image budget (summed over requests: an image left out of three requests counts
/// three). Counts only: never a path, a region, a page number, or pixels.
pub(in crate::catalog) const AGENT_ATTACHED_IMAGES: EventRule = EventRule {
    name: "agent attached images",
    since: 2,
    properties: &[
        ("session_id", required(uuid())),
        ("image_attached_original_count", required(count())),
        ("image_attached_png_count", required(count())),
        ("image_attached_jpeg_count", required(count())),
        ("image_resized_count", required(count())),
        ("image_cropped_count", required(count())),
        ("image_padded_count", required(count())),
        ("image_pdf_page_count", required(count())),
        ("image_evicted_count", required(count())),
    ],
};
