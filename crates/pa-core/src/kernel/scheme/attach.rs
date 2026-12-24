//! `(attach-image path ... crop: (list x y w h) pages: pages)`: image files
//! and PDF pages loaded into the model's context as attachments of the running cell.
//!
//! PNG, JPEG, GIF and WebP are accepted by their signatures, at most 20 MB
//! and 36 megapixels on disk, and every one is decoded in full before any is
//! attached, so a bad path leaves none behind. What the model is sent:
//!
//! - An image already within the limits (at most [`MAX_EDGE`] and at least
//!   [`MIN_EDGE`] pixels a side, its base64 text within [`MAX_DATA_CHARS`]) is
//!   attached as it is.
//! - Any other is fitted to [`MAX_EDGE`] on its longest side and encoded as
//!   PNG and as JPEG, and the smaller one that fits is sent: PNG wins for
//!   screenshots, text, diagrams and UI, JPEG for photos. A translucent image
//!   is only ever PNG. When neither fits, the JPEG quality steps down
//!   ([`JPEG_QUALITIES`]) before the size does ([`SCALE_STEPS`]), and nothing
//!   is shrunk below [`FLOOR_EDGE`]; only a translucent image no PNG can fit is
//!   laid over gray and sent as JPEG. WebP is not offered: the encoder here
//!   is lossless only, and some local backends cannot read WebP.
//! - An image under [`MIN_EDGE`] on a side is padded to it at the top-left
//!   (a tiny one is first scaled up by a whole factor), so providers that
//!   reject sub-patch images still take it.
//! - `crop:` attaches one region of one image, in the original's pixels, at
//!   full detail (fitted only if the region itself is past [`MAX_EDGE`]).
//! - A PDF (by its `%PDF-` signature) attaches its pages rendered to PNG by
//!   poppler ([`pdf`]): the first, or those `pages:` names, at most
//!   [`pdf::MAX_PAGES`] in a call. Each is named `doc.pdf page N of M`, its
//!   line says the resolution, and it is fitted like any image; `crop:`
//!   takes one page's region in the rendered page's pixels.
//!
//! Each image that was changed gets a line in the reply saying what was sent
//! and how its coordinates map back to the file (`multiply coordinates by N`,
//! or the region's offset), so a measurement or a click position read off the
//! attachment is right. Decoding and encoding are the `image` crate's.
//!
//! The images can go elsewhere than the context ([`Delivery`]): with `ask:`
//! they and the question go to a model that sees images in a request of their
//! own (the `image.describe` host request) and its answer is the cell's value;
//! on a session whose model takes no images they are described as text by the
//! `imageModel` setting's model instead.

use std::fmt::Write as _;
use std::io::Cursor;
use std::path::PathBuf;

use anyhow::{anyhow, bail, Context};
use base64::Engine as _;
use image::codecs::gif::GifDecoder;
use image::codecs::jpeg::JpegEncoder;
use image::codecs::png::PngDecoder;
use image::codecs::webp::WebPDecoder;
use image::{
    AnimationDecoder, DynamicImage, GenericImage, GenericImageView, ImageDecoder, ImageFormat,
    ImageReader, Rgba, RgbaImage,
};
use serde_json::{json, Value};

use super::cell::{CellHandle, CellRecord};
use crate::tools::kernel_cell::KernelAttachment;
use crate::tools::path_utils::resolve_to_cwd;

mod pdf;

pub(super) use pdf::Pages;

const MAX_SOURCE_BYTES: u64 = 20_000_000;
const MAX_SOURCE_PIXELS: u64 = 36_000_000;
/// The longest base64 text one attachment may carry (about 525 KB of image):
/// far under every provider's per-image limit (Anthropic's 5 MB is the
/// smallest), and small enough that clients render and replay image-heavy
/// sessions cheaply.
pub(super) const MAX_DATA_CHARS: usize = 700_000;
/// The longest side an image is sent at: the edge Claude models read images
/// at without scaling them down themselves.
const MAX_EDGE: u32 = 1568;
/// The shortest side an image is sent at: smaller ones are padded, since
/// providers refuse images below their patch size.
const MIN_EDGE: u32 = 200;
/// No image is shrunk below this many pixels on its longest side to fit.
const FLOOR_EDGE: u32 = 100;
/// The quality of the first JPEG candidate, then of each step down.
const JPEG_QUALITIES: [u8; 5] = [80, 70, 60, 50, 40];
/// The sizes tried, as fractions of the fitted size, once no quality fits.
const SCALE_STEPS: [f64; 5] = [1.0, 0.75, 0.5, 0.35, 0.25];
/// What a translucent image is laid over when only a JPEG can fit it.
const BACKGROUND: Rgba<u8> = Rgba([0x88, 0x88, 0x88, 0xff]);

/// The region `crop:` names, in the original's pixels.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct Crop {
    x: u32,
    y: u32,
    width: u32,
    height: u32,
}

impl Crop {
    /// The region of `crop: (list x y w h)`, as the cell passed it.
    ///
    /// # Errors
    ///
    /// Not four non-negative integers, or an empty region.
    pub(super) fn parse(value: &Value) -> anyhow::Result<Option<Self>> {
        let wrong = || {
            anyhow!(
                "attach-image: crop: takes (list x y w h): four whole numbers of pixels, x and y \
                 from the image's top-left, w and h above zero"
            )
        };
        let parts = match value {
            Value::Null | Value::Bool(false) => return Ok(None),
            Value::Array(parts) => parts,
            _ => return Err(wrong()),
        };
        let numbers: Vec<u32> = parts
            .iter()
            .map(|part| part.as_u64().and_then(|value| u32::try_from(value).ok()))
            .collect::<Option<_>>()
            .ok_or_else(wrong)?;
        let [x, y, width, height] = numbers[..] else {
            return Err(wrong());
        };
        if width == 0 || height == 0 {
            return Err(wrong());
        }
        Ok(Some(Crop {
            x,
            y,
            width,
            height,
        }))
    }
}

/// What one attached image was, for the session's adoption telemetry: its
/// format as sent and how it was changed. Never a path or pixels.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum ImageFact {
    /// Sent as the file is.
    Original,
    Png,
    Jpeg,
    Resized,
    Cropped,
    Padded,
    /// A rendered PDF page.
    PdfPage,
    /// Shown to a model with `ask:`'s question instead of attached (one per call).
    Asked,
    /// Described as text for a session whose model takes no images (one per call).
    Described,
}

impl ImageFact {
    /// The fact's name on the `image.attached` host request.
    pub(super) fn name(self) -> &'static str {
        match self {
            ImageFact::Original => "original",
            ImageFact::Png => "png",
            ImageFact::Jpeg => "jpeg",
            ImageFact::Resized => "resized",
            ImageFact::Cropped => "cropped",
            ImageFact::Padded => "padded",
            ImageFact::PdfPage => "pdf_page",
            ImageFact::Asked => "asked",
            ImageFact::Described => "described",
        }
    }
}

/// Where `attach-image` sends the images it prepared.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Delivery {
    /// Into the model's context, as attachments of the cell.
    Attach,
    /// With `ask:`'s question to a model that sees images (the session's
    /// own when it does, else the `imageModel` setting's); the answer is the
    /// cell's value.
    Ask {
        question: String,
        session_sees: bool,
    },
    /// To the `imageModel` setting's model, whose description is the cell's
    /// value: the session's model takes no images.
    Describe,
}

impl Delivery {
    /// The delivery of `ask:` (a question, or `#f`) on a session whose model
    /// does or does not take images (`session_sees`).
    ///
    /// # Errors
    ///
    /// A question that is not a string.
    pub(super) fn parse(ask: &Value, session_sees: bool) -> anyhow::Result<Self> {
        match (ask, session_sees) {
            (Value::Null | Value::Bool(false), true) => Ok(Delivery::Attach),
            (Value::Null | Value::Bool(false), false) => Ok(Delivery::Describe),
            (Value::String(question), _) => Ok(Delivery::Ask {
                question: question.clone(),
                session_sees,
            }),
            (other, _) => bail!(
                "attach-image: ask: takes a question string: (attach-image path ask: \"what does \
                 the error say?\"), not {other}"
            ),
        }
    }

    /// The `image.describe` request for `prepared`; `None` for [`Delivery::Attach`].
    pub(super) fn request(&self, prepared: &[Prepared]) -> Option<Value> {
        let images: Vec<Value> = prepared
            .iter()
            .map(|one| json!({"mimeType": one.attachment.mime_type, "data": one.attachment.data}))
            .collect();
        match self {
            Delivery::Attach => None,
            Delivery::Ask {
                question,
                session_sees,
            } => Some(json!({
                "type": "image.describe",
                "images": images,
                "question": question,
                "viewer": if *session_sees { "session" } else { "imageModel" },
            })),
            Delivery::Describe => Some(json!({
                "type": "image.describe",
                "images": images,
                "question": null,
                "viewer": "imageModel",
            })),
        }
    }

    /// The cell's value from the `image.describe` `reply` about `prepared`,
    /// and its fact; the coordinate lines follow when an image was changed.
    ///
    /// # Errors
    ///
    /// A reply without its text.
    pub(super) fn answered(
        &self,
        prepared: &[Prepared],
        reply: &Value,
    ) -> anyhow::Result<(Value, ImageFact)> {
        let text = reply
            .get("text")
            .and_then(Value::as_str)
            .ok_or_else(|| anyhow!("attach-image: the image model's reply has no text"))?;
        let model = reply
            .get("model")
            .and_then(Value::as_str)
            .unwrap_or("the image model");
        let named: Vec<&str> = prepared.iter().map(|one| one.shown.as_str()).collect();
        let (mut message, fact) = match self {
            Delivery::Ask { .. } | Delivery::Attach => (text.to_string(), ImageFact::Asked),
            Delivery::Describe => (
                format!(
                    "Described {} image(s) as text with {model}, since this session's model does \
                     not take images: {}. This is {model}'s description, not the image \
                     itself:\n\n{text}",
                    named.len(),
                    named.join(", ")
                ),
                ImageFact::Described,
            ),
        };
        let notes: Vec<&str> = prepared
            .iter()
            .filter_map(|one| one.note.as_deref())
            .collect();
        if !notes.is_empty() {
            let _ = write!(
                message,
                "\n\nAs {model} was shown them (map coordinates back to the file as each line \
                 says):\n- {}",
                notes.join("\n- ")
            );
        }
        Ok((json!(message), fact))
    }
}

/// One encoding of a prepared image.
struct Encoded {
    data: String,
    mime_type: &'static str,
    label: &'static str,
    fact: ImageFact,
}

fn base64(bytes: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

fn png(image: &DynamicImage, keep_alpha: bool) -> anyhow::Result<Encoded> {
    let mut bytes = Vec::new();
    let image = if keep_alpha {
        DynamicImage::ImageRgba8(image.to_rgba8())
    } else {
        DynamicImage::ImageRgb8(image.to_rgb8())
    };
    image.write_to(&mut Cursor::new(&mut bytes), ImageFormat::Png)?;
    Ok(Encoded {
        data: base64(&bytes),
        mime_type: "image/png",
        label: "PNG",
        fact: ImageFact::Png,
    })
}

fn jpeg(image: &DynamicImage, quality: u8) -> anyhow::Result<Encoded> {
    let mut bytes = Vec::new();
    JpegEncoder::new_with_quality(&mut bytes, quality).encode_image(&image.to_rgb8())?;
    Ok(Encoded {
        data: base64(&bytes),
        mime_type: "image/jpeg",
        label: "JPEG",
        fact: ImageFact::Jpeg,
    })
}

/// `image` laid over [`BACKGROUND`].
fn flattened(image: &DynamicImage) -> DynamicImage {
    let mut flat = RgbaImage::from_pixel(image.width(), image.height(), BACKGROUND);
    for (pixel, over) in flat.pixels_mut().zip(image.to_rgba8().pixels()) {
        let alpha = u32::from(over.0[3]);
        for channel in 0..3 {
            let blended =
                u32::from(over.0[channel]) * alpha + u32::from(pixel.0[channel]) * (255 - alpha);
            pixel.0[channel] = ((blended + 127) / 255) as u8;
        }
    }
    DynamicImage::ImageRgba8(flat)
}

/// `content` on a canvas at least [`MIN_EDGE`] a side, at its top-left, the
/// rest filled with its own top-left pixel; `None` when it needs no padding.
fn padded(content: &DynamicImage) -> Option<DynamicImage> {
    let (width, height) = content.dimensions();
    if width >= MIN_EDGE && height >= MIN_EDGE {
        return None;
    }
    let fill = content.get_pixel(0, 0);
    let mut canvas = RgbaImage::from_pixel(width.max(MIN_EDGE), height.max(MIN_EDGE), fill);
    canvas
        .copy_from(&content.to_rgba8(), 0, 0)
        .expect("the canvas is at least the content's size");
    Some(DynamicImage::ImageRgba8(canvas))
}

/// One image as it is sent: its path as the cell gave it, its attachment,
/// the reply's line about it (none when it is sent as the file is), and its
/// facts.
pub(super) struct Prepared {
    shown: String,
    attachment: KernelAttachment,
    note: Option<String>,
    facts: Vec<ImageFact>,
}

/// The `{:.4}`-ish factor `n` written without trailing zeros.
fn factor(n: f64) -> String {
    let text = format!("{n:.4}");
    text.trim_end_matches('0').trim_end_matches('.').to_string()
}

/// Fit, pad, encode and describe `image` (already oriented and cropped, the
/// original being `original` and the region `crop`).
fn encode_fitted(
    shown: &str,
    image: &DynamicImage,
    original: (u32, u32),
    crop: Option<Crop>,
    animated: bool,
) -> anyhow::Result<Prepared> {
    let (width, height) = image.dimensions();
    let longest = width.max(height);
    let translucent = image.color().has_alpha() && image.to_rgba8().pixels().any(|p| p.0[3] < 255);
    // A tiny image is scaled up by a whole factor before it is padded, so its
    // pixels stay square and its coordinates divide evenly.
    let upscale = if longest < MIN_EDGE {
        (MIN_EDGE / longest).max(1)
    } else {
        1
    };
    let fit = if upscale > 1 {
        f64::from(upscale)
    } else {
        f64::min(1.0, f64::from(MAX_EDGE) / f64::from(longest))
    };
    let mut composited = false;
    let mut chosen = None;
    'fit: for opaque_only in [false, true] {
        if opaque_only {
            if !translucent {
                break;
            }
            composited = true;
        }
        for step in SCALE_STEPS {
            let scale = fit * step;
            let size = (
                ((f64::from(width) * scale).round() as u32).max(1),
                ((f64::from(height) * scale).round() as u32).max(1),
            );
            if step < 1.0 && size.0.max(size.1) < FLOOR_EDGE {
                break;
            }
            let content = if size == (width, height) {
                image.clone()
            } else if upscale > 1 {
                image.resize_exact(size.0, size.1, image::imageops::FilterType::Nearest)
            } else {
                image.resize_exact(size.0, size.1, image::imageops::FilterType::Lanczos3)
            };
            let content = if composited {
                flattened(&content)
            } else {
                content
            };
            let canvas = padded(&content);
            let sent = canvas.as_ref().unwrap_or(&content);
            let alpha = translucent && !composited;
            let mut candidates = vec![png(sent, alpha)?];
            if !alpha {
                candidates.push(jpeg(sent, JPEG_QUALITIES[0])?);
            }
            candidates.sort_by_key(|candidate| candidate.data.len());
            let mut fitting = candidates
                .into_iter()
                .find(|candidate| candidate.data.len() <= MAX_DATA_CHARS);
            if fitting.is_none() && !alpha {
                for quality in &JPEG_QUALITIES[1..] {
                    let candidate = jpeg(sent, *quality)?;
                    if candidate.data.len() <= MAX_DATA_CHARS {
                        fitting = Some(candidate);
                        break;
                    }
                }
            }
            if let Some(encoded) = fitting {
                chosen = Some((encoded, size, canvas.map(|canvas| canvas.dimensions())));
                break 'fit;
            }
        }
    }
    let Some((encoded, size, canvas)) = chosen else {
        bail!(
            "attach-image: {shown} could not be compressed below {}KB of base64 at {FLOOR_EDGE} \
             pixels or more; crop a region with crop: or resize it first",
            MAX_DATA_CHARS / 1000
        );
    };
    let mut facts = vec![encoded.fact];
    let mut parts = Vec::new();
    match crop {
        Some(region) => {
            facts.push(ImageFact::Cropped);
            parts.push(format!(
                "region x={} y={} w={} h={} of the original {}x{}",
                region.x, region.y, region.width, region.height, original.0, original.1
            ));
        }
        None => parts.push(format!("original {}x{}", original.0, original.1)),
    }
    parts.push(format!("shown at {}x{} {}", size.0, size.1, encoded.label));
    let unscaled = size == (width, height);
    if !unscaled {
        facts.push(ImageFact::Resized);
    }
    if let Some((canvas_width, canvas_height)) = canvas {
        facts.push(ImageFact::Padded);
        parts.push(format!(
            "padded to {canvas_width}x{canvas_height} with the image at the top-left"
        ));
    }
    // Shown pixel (X, Y) is original pixel (x0 + X * n, y0 + Y * n).
    let n = f64::from(width) / f64::from(size.0);
    match crop {
        Some(region) if unscaled => parts.push(format!(
            "original coordinates are ({} + X, {} + Y)",
            region.x, region.y
        )),
        Some(region) => parts.push(format!(
            "original coordinates are ({} + X × {n}, {} + Y × {n})",
            region.x,
            region.y,
            n = factor(n)
        )),
        None if !unscaled => parts.push(format!("multiply coordinates by {}", factor(n))),
        None => {}
    }
    if animated {
        parts.push("animated image flattened to its first frame".to_string());
    }
    if composited {
        parts.push("transparent pixels laid over #888888 to fit".to_string());
    }
    Ok(Prepared {
        shown: shown.to_string(),
        attachment: KernelAttachment {
            mime_type: encoded.mime_type.to_string(),
            data: encoded.data,
        },
        note: Some(format!("{shown}: {}", parts.join("; "))),
        facts,
    })
}

/// One image to attach: an image file's bytes, or one rendered PDF page.
struct Source {
    /// How the reply names it: the path, or `doc.pdf page 2 of 5`.
    shown: String,
    bytes: Vec<u8>,
    /// The resolution a PDF page was rendered at.
    rendered_dpi: Option<u32>,
}

/// One path of a call, before any PDF page renders.
enum Input<'a> {
    Image(Source),
    Pdf { shown: &'a str, file: PathBuf },
}

/// Prepare each of `paths` (the one image's `crop` region when given;
/// `pages` of each PDF, the first by default) as it is sent, every one
/// before any is delivered.
///
/// # Errors
///
/// A path that is not a string, not a regular file, too large, not one of
/// the four formats or a PDF, not decodable, or not compressible to the
/// limit; a crop of more than one image, or outside its image; `pages` with
/// a path that is not a PDF, past a PDF's last page, or more than
/// [`pdf::MAX_PAGES`] pages in all; a PDF poppler cannot render.
pub(super) fn prepare(
    cell: &CellHandle,
    runtime: &tokio::runtime::Handle,
    paths: &[Value],
    crop: Option<Crop>,
    pages: Option<pdf::Pages>,
) -> anyhow::Result<Vec<Prepared>> {
    if crop.is_some() && paths.len() != 1 {
        bail!("attach-image: crop: takes exactly one image path");
    }
    let cwd = cell.session().cwd.to_string_lossy().into_owned();
    let mut inputs = Vec::new();
    for path in paths {
        let shown = path
            .as_str()
            .ok_or_else(|| anyhow!("attach-image: each path must be a string"))?;
        let file = PathBuf::from(resolve_to_cwd(shown, &cwd));
        if !file.is_file() {
            bail!("attach-image: {shown} is not an existing regular file");
        }
        let mut signature = [0u8; pdf::SIGNATURE.len()];
        let read = std::fs::File::open(&file)
            .and_then(|mut opened| std::io::Read::read(&mut opened, &mut signature))
            .with_context(|| format!("attach-image: {shown} cannot be read"))?;
        if signature[..read] == *pdf::SIGNATURE {
            inputs.push(Input::Pdf { shown, file });
            continue;
        }
        if pages.is_some() {
            bail!("attach-image: pages: picks pages of a PDF, and {shown} is not a PDF");
        }
        let size = std::fs::metadata(&file)
            .with_context(|| format!("attach-image: {shown} cannot be read"))?
            .len();
        if size > MAX_SOURCE_BYTES {
            bail!(
                "attach-image: {shown} is {}MB; images must be under {}MB. Resize it first.",
                size / 1_000_000,
                MAX_SOURCE_BYTES / 1_000_000
            );
        }
        let bytes = std::fs::read(&file)
            .with_context(|| format!("attach-image: {shown} cannot be read"))?;
        inputs.push(Input::Image(Source {
            shown: shown.to_string(),
            bytes,
            rendered_dpi: None,
        }));
    }
    // Counted before any page renders.
    let pages = pages.unwrap_or_else(|| pdf::Pages(vec![1]));
    let pdf_pages = pages.0.len()
        * inputs
            .iter()
            .filter(|input| matches!(input, Input::Pdf { .. }))
            .count();
    if pdf_pages > pdf::MAX_PAGES {
        bail!(
            "attach-image: this call asks for {pdf_pages} PDF pages; one call attaches at most \
             {} PDF pages, so ask for the rest in another call",
            pdf::MAX_PAGES
        );
    }
    let mut sources = Vec::new();
    for input in inputs {
        match input {
            Input::Image(source) => sources.push(source),
            Input::Pdf { shown, file } => {
                for page in pdf::render(
                    &file,
                    shown,
                    &pages,
                    MAX_SOURCE_PIXELS,
                    &cell.signal(),
                    runtime,
                )? {
                    sources.push(Source {
                        shown: format!("{shown} page {} of {}", page.number, page.of),
                        bytes: page.png,
                        rendered_dpi: Some(page.dpi),
                    });
                }
            }
        }
    }
    if crop.is_some() && sources.len() != 1 {
        bail!("attach-image: crop: takes exactly one PDF page: pick it with pages:");
    }
    sources
        .into_iter()
        .map(|source| prepare_one(source, crop))
        .collect()
}

/// Prepare the images a note on a question's option carries (`question.note_images`'s
/// `{handle, mimeType, data}`), each named by its handle, as `attach-image` prepares a file:
/// within the same 20 MB, decoded in full, fitted when past the limits.
///
/// # Errors
///
/// An image that is not base64, is too large, is not one of the four formats, or does not
/// decode.
pub(super) fn prepare_note_images(images: &[Value]) -> anyhow::Result<Vec<Prepared>> {
    images
        .iter()
        .map(|image| {
            let shown = image
                .get("handle")
                .and_then(Value::as_str)
                .ok_or_else(|| anyhow!("a note image has no handle"))?
                .to_string();
            let bytes = base64::engine::general_purpose::STANDARD
                .decode(
                    image
                        .get("data")
                        .and_then(Value::as_str)
                        .unwrap_or_default(),
                )
                .with_context(|| format!("{shown} is not base64 image data"))?;
            if bytes.len() as u64 > MAX_SOURCE_BYTES {
                bail!(
                    "{shown} is {}MB; images must be under {}MB",
                    bytes.len() / 1_000_000,
                    MAX_SOURCE_BYTES / 1_000_000
                );
            }
            prepare_one(
                Source {
                    shown,
                    bytes,
                    rendered_dpi: None,
                },
                None,
            )
        })
        .collect()
}

/// Prepare one image as it is sent: checked by its signature, decoded in full, and attached as
/// it is when within the limits, else fitted (`crop`'s region of it only, when given).
fn prepare_one(
    Source {
        shown,
        bytes,
        rendered_dpi,
    }: Source,
    crop: Option<Crop>,
) -> anyhow::Result<Prepared> {
    let format = if bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        ImageFormat::Png
    } else if bytes.starts_with(b"\xff\xd8\xff") {
        ImageFormat::Jpeg
    } else if bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a") {
        ImageFormat::Gif
    } else if bytes.starts_with(b"RIFF") && bytes.get(8..12) == Some(b"WEBP") {
        ImageFormat::WebP
    } else {
        bail!(
            "attach-image: {shown} is not a supported image (PNG, JPEG, GIF, WebP) or a PDF. Only \
images and PDF pages can be loaded into context; read other files with (fs-read path) or (bash \
command)."
        );
    };
    let unreadable = || {
        format!("attach-image: {shown} is not a readable supported image (PNG, JPEG, GIF, WebP)")
    };
    let (width, height) = ImageReader::with_format(Cursor::new(&bytes), format)
        .into_dimensions()
        .with_context(unreadable)?;
    let pixels = u64::from(width) * u64::from(height);
    if pixels > MAX_SOURCE_PIXELS {
        bail!(
            "attach-image: {shown} is {width}x{height} ({}MP); images must be at most {}MP. \
Resize it first.",
            pixels / 1_000_000,
            MAX_SOURCE_PIXELS / 1_000_000
        );
    }
    let animated = match format {
        ImageFormat::Gif => {
            GifDecoder::new(Cursor::new(&bytes))
                .with_context(unreadable)?
                .into_frames()
                .take(2)
                .count()
                > 1
        }
        ImageFormat::Png => PngDecoder::new(Cursor::new(&bytes))
            .and_then(|decoder| decoder.is_apng())
            .with_context(unreadable)?,
        ImageFormat::WebP => WebPDecoder::new(Cursor::new(&bytes))
            .with_context(unreadable)?
            .has_animation(),
        // The signatures above admit only the four formats.
        _ => false,
    };
    // Decoded in full: a file that only starts like an image is refused
    // here, before anything is attached.
    let mut decoder = ImageReader::with_format(Cursor::new(&bytes), format)
        .into_decoder()
        .with_context(unreadable)?;
    let orientation = decoder.orientation().with_context(unreadable)?;
    let mut image = DynamicImage::from_decoder(decoder).with_context(unreadable)?;
    let within = width.max(height) <= MAX_EDGE
        && width.min(height) >= MIN_EDGE
        && bytes.len().div_ceil(3) * 4 <= MAX_DATA_CHARS;
    let mut one = if crop.is_none() && within {
        let (note, facts) = match rendered_dpi {
            Some(dpi) => (
                Some(format!(
                    "{shown}: rendered at {dpi} dpi as {width}x{height} PNG"
                )),
                vec![ImageFact::Png],
            ),
            None => (None, vec![ImageFact::Original]),
        };
        Prepared {
            shown: shown.clone(),
            attachment: KernelAttachment {
                mime_type: format.to_mime_type().to_string(),
                data: base64(&bytes),
            },
            note,
            facts,
        }
    } else {
        image.apply_orientation(orientation);
        let original = image.dimensions();
        if let Some(region) = crop {
            let inside = u64::from(region.x) + u64::from(region.width) <= u64::from(original.0)
                && u64::from(region.y) + u64::from(region.height) <= u64::from(original.1);
            if !inside {
                bail!(
                    "attach-image: crop: (list {} {} {} {}) is not inside {shown}, which is \
                     {}x{}: x + w must be at most {} and y + h at most {}",
                    region.x,
                    region.y,
                    region.width,
                    region.height,
                    original.0,
                    original.1,
                    original.0,
                    original.1
                );
            }
            image = image.crop_imm(region.x, region.y, region.width, region.height);
        }
        let label = match rendered_dpi {
            Some(dpi) => format!("{shown} rendered at {dpi} dpi"),
            None => shown.clone(),
        };
        encode_fitted(&label, &image, original, crop, animated)?
    };
    if rendered_dpi.is_some() {
        one.shown = shown;
        one.facts.push(ImageFact::PdfPage);
    }
    Ok(one)
}

/// Attach each of `prepared` to `cell`: a line naming what was loaded and how
/// each changed image maps back to its file, and the images' facts.
pub(super) fn attach(cell: &CellHandle, prepared: Vec<Prepared>) -> (Value, Vec<ImageFact>) {
    let count = prepared.len();
    let mut named = Vec::new();
    let mut notes = Vec::new();
    let mut facts = Vec::new();
    for one in prepared {
        cell.record(CellRecord::Attachment(one.attachment));
        named.push(one.shown);
        notes.extend(one.note);
        facts.extend(one.facts);
    }
    let mut message = format!("Loaded {count} image(s) into context: {}", named.join(", "));
    if !notes.is_empty() {
        message.push_str("\nAs sent (map coordinates back to the file as each line says):\n- ");
        message.push_str(&notes.join("\n- "));
    }
    (json!(message), facts)
}

#[cfg(test)]
mod tests {
    use std::sync::{Arc, Mutex};

    use base64::Engine as _;
    use image::{GenericImageView, ImageFormat, Rgba, RgbaImage};
    use serde_json::json;

    use crate::kernel::scheme::SchemeKernelProvisioner;
    use crate::kernel::shared::{host_handler, HostRequestHandlers, HostRequestPayload};
    use crate::tools::kernel_cell::{
        ExecuteResult, KernelAttachment, KernelExecuteOptions, KernelProvisioner,
    };

    /// One cell in a kernel working in `dir` whose model takes `input`.
    async fn run(dir: &std::path::Path, input: &[&str], code: &str) -> ExecuteResult {
        run_asking(dir, input, code).await.0
    }

    /// [`run`], and the `image.describe` requests the cell sent, each answered
    /// "A red square." by `v/see`.
    async fn run_asking(
        dir: &std::path::Path,
        input: &[&str],
        code: &str,
    ) -> (ExecuteResult, Vec<serde_json::Value>) {
        let model = json!({"id": "p/m", "input": input});
        let asked = Arc::new(Mutex::new(Vec::new()));
        let mut handlers = HostRequestHandlers::new();
        handlers.register(
            "model.info",
            host_handler(move |_payload: HostRequestPayload| {
                let model = model.clone();
                async move { Ok(model) }
            }),
        );
        let requests = Arc::clone(&asked);
        handlers.register(
            "image.describe",
            host_handler(move |payload: HostRequestPayload| {
                requests.lock().unwrap().push(payload.data);
                async move { Ok(json!({"text": "A red square.", "model": "v/see"})) }
            }),
        );
        let result = SchemeKernelProvisioner::new(handlers, dir)
            .ensure(None, None)
            .await
            .unwrap()
            .execute(
                code,
                KernelExecuteOptions {
                    signal: None,
                    timeout_ms: None,
                    on_stream: None,
                    on_late_sent_agent_message: None,
                    tool_call_id: None,
                },
            )
            .await
            .unwrap();
        let asked = asked.lock().unwrap().clone();
        (result, asked)
    }

    /// The decoded pixels and format of `attachment`.
    fn decoded(attachment: &KernelAttachment) -> (image::DynamicImage, ImageFormat) {
        let bytes = base64::engine::general_purpose::STANDARD
            .decode(&attachment.data)
            .unwrap();
        let format = image::guess_format(&bytes).unwrap();
        (image::load_from_memory(&bytes).unwrap(), format)
    }

    /// A screenshot-like image: flat background, a few solid panels and thin rules.
    fn screenshot(width: u32, height: u32) -> RgbaImage {
        RgbaImage::from_fn(width, height, |x, y| {
            if y % 40 == 0 || x % 300 == 0 {
                Rgba([30, 30, 30, 255])
            } else if (x / 300 + y / 200) % 3 == 0 {
                Rgba([40, 90, 200, 255])
            } else {
                Rgba([250, 250, 250, 255])
            }
        })
    }

    /// A photo-like image: every pixel different.
    fn photo(width: u32, height: u32) -> RgbaImage {
        let mut seed: u32 = 7;
        RgbaImage::from_fn(width, height, |x, y| {
            seed = seed.wrapping_mul(1_103_515_245).wrapping_add(12_345);
            let noise = (seed >> 16) as u8;
            Rgba([
                noise,
                ((x + y) / 12) as u8 ^ (noise / 2),
                (y / 5) as u8,
                255,
            ])
        })
    }

    /// An image within the limits is sent as its file; a large screenshot is
    /// fitted and sent as PNG and a large photo as JPEG; a large translucent
    /// one stays PNG with its transparency; a tiny one is scaled up and
    /// padded; each changed one says how its coordinates map back. A file
    /// that is not an image attaches nothing.
    #[tokio::test(flavor = "multi_thread")]
    async fn images_are_fitted_encoded_padded_and_described() {
        let dir = tempfile::tempdir().unwrap();
        let within = dir.path().join("within.png");
        screenshot(400, 300)
            .save_with_format(&within, ImageFormat::Png)
            .unwrap();
        screenshot(2000, 1000)
            .save_with_format(dir.path().join("screen.png"), ImageFormat::Png)
            .unwrap();
        photo(2000, 1000)
            .save_with_format(dir.path().join("photo.png"), ImageFormat::Png)
            .unwrap();
        RgbaImage::from_fn(1600, 800, |x, y| {
            Rgba([
                (x / 8) as u8,
                (y / 4) as u8,
                90,
                if x < 800 { 0 } else { 255 },
            ])
        })
        .save_with_format(dir.path().join("wide.png"), ImageFormat::Png)
        .unwrap();
        RgbaImage::from_pixel(20, 10, Rgba([200, 10, 10, 255]))
            .save_with_format(dir.path().join("tiny.png"), ImageFormat::Png)
            .unwrap();
        std::fs::write(dir.path().join("notes.txt"), "not an image").unwrap();

        let all = run(
            dir.path(),
            &["text", "image"],
            r#"(display (attach-image "within.png" "screen.png" "photo.png" "wide.png" "tiny.png"))"#,
        )
        .await;
        let mixed = run(
            dir.path(),
            &["text", "image"],
            r#"(attach-image "within.png" "notes.txt")"#,
        )
        .await;

        let shapes: Vec<((u32, u32), ImageFormat)> = all.attachments[1..]
            .iter()
            .map(|attachment| {
                let (image, format) = decoded(attachment);
                (image.dimensions(), format)
            })
            .collect();
        let (wide, _) = decoded(&all.attachments[3]);
        let refused = |result: ExecuteResult, reason: &str| {
            (
                result
                    .error
                    .is_some_and(|error| error.evalue.contains(reason)),
                result.attachments,
            )
        };
        assert_eq!(
            (
                all.stdout,
                all.attachments[0].clone(),
                shapes,
                // The left half was transparent and still is.
                wide.to_rgba8().get_pixel(100, 300).0[3],
                all.attachments
                    .iter()
                    .all(|attachment| attachment.data.len() <= crate::kernel::scheme::attach::MAX_DATA_CHARS),
                refused(mixed, "notes.txt is not a supported image"),
            ),
            (
                "Loaded 5 image(s) into context: within.png, screen.png, photo.png, wide.png, tiny.png\n\
                 As sent (map coordinates back to the file as each line says):\n\
                 - screen.png: original 2000x1000; shown at 1568x784 PNG; multiply coordinates by 1.2755\n\
                 - photo.png: original 2000x1000; shown at 1568x784 JPEG; multiply coordinates by 1.2755\n\
                 - wide.png: original 1600x800; shown at 1568x784 PNG; multiply coordinates by 1.0204\n\
                 - tiny.png: original 20x10; shown at 200x100 PNG; padded to 200x200 with the image at the \
                 top-left; multiply coordinates by 0.1"
                    .to_string(),
                KernelAttachment {
                    mime_type: "image/png".to_string(),
                    data: base64::engine::general_purpose::STANDARD
                        .encode(std::fs::read(&within).unwrap()),
                },
                vec![
                    ((1568, 784), ImageFormat::Png),
                    ((1568, 784), ImageFormat::Jpeg),
                    ((1568, 784), ImageFormat::Png),
                    ((200, 200), ImageFormat::Png),
                ],
                0,
                true,
                (true, Vec::new()),
            )
        );
    }

    /// `ask:` sends the prepared image and the question to the model that
    /// sees images (the session's own here) and returns its answer; on a model
    /// that takes no images a plain call has the image model describe it and
    /// returns the description, marked as one. Neither attaches the image.
    #[tokio::test(flavor = "multi_thread")]
    async fn an_ask_returns_the_answer_and_a_blind_model_gets_a_description() {
        let dir = tempfile::tempdir().unwrap();
        let within = dir.path().join("within.png");
        screenshot(400, 300)
            .save_with_format(&within, ImageFormat::Png)
            .unwrap();
        let data =
            base64::engine::general_purpose::STANDARD.encode(std::fs::read(&within).unwrap());
        let (asked, ask_requests) = run_asking(
            dir.path(),
            &["text", "image"],
            r#"(display (attach-image "within.png" ask: "What color is it?"))"#,
        )
        .await;
        let (described, describe_requests) = run_asking(
            dir.path(),
            &["text"],
            r#"(display (attach-image "within.png"))"#,
        )
        .await;
        let image = json!([{"mimeType": "image/png", "data": data}]);
        assert_eq!(
            (
                (asked.stdout, asked.attachments, ask_requests),
                (described.stdout, described.attachments, describe_requests),
            ),
            (
                (
                    "A red square.".to_string(),
                    Vec::new(),
                    vec![json!({
                        "type": "image.describe",
                        "images": image,
                        "question": "What color is it?",
                        "viewer": "session",
                    })],
                ),
                (
                    "Described 1 image(s) as text with v/see, since this session's model does not \
                     take images: within.png. This is v/see's description, not the image \
                     itself:\n\nA red square."
                        .to_string(),
                    Vec::new(),
                    vec![json!({
                        "type": "image.describe",
                        "images": image,
                        "question": null,
                        "viewer": "imageModel",
                    })],
                ),
            )
        );
    }

    /// `crop:` sends one region of one image at its own pixels and names the
    /// offset; a region outside the image, a crop of two images, a crop given
    /// twice and an option the function does not take are refused.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_crop_sends_its_region_at_full_detail_and_bad_crops_are_refused() {
        let dir = tempfile::tempdir().unwrap();
        let source = screenshot(2000, 1000);
        source
            .save_with_format(dir.path().join("screen.png"), ImageFormat::Png)
            .unwrap();
        let region = run(
            dir.path(),
            &["text", "image"],
            r#"(display (attach-image "screen.png" crop: (list 100 50 300 250)))"#,
        )
        .await;
        let (shown, format) = decoded(&region.attachments[0]);
        let expected = image::imageops::crop_imm(&source, 100, 50, 300, 250).to_image();
        let errors = |code: &str| {
            let dir = dir.path().to_path_buf();
            let code = code.to_string();
            async move {
                let result = run(&dir, &["text", "image"], &code).await;
                (
                    result.error.map(|error| error.evalue),
                    result.attachments.len(),
                )
            }
        };
        let outside = errors(r#"(attach-image "screen.png" crop: (list 1900 0 200 100))"#).await;
        let two =
            errors(r#"(attach-image "screen.png" "screen.png" crop: (list 0 0 300 300))"#).await;
        let twice =
            errors(r#"(attach-image "screen.png" crop: (list 0 0 9 9) crop: (list 0 0 9 9))"#)
                .await;
        let unknown = errors(r#"(attach-image "screen.png" zoom: 2)"#).await;
        let contains = |(error, attached): (Option<String>, usize), needle: &str| {
            (error.is_some_and(|error| error.contains(needle)), attached)
        };
        assert_eq!(
            (
                region.stdout,
                format,
                shown.to_rgba8() == expected,
                contains(outside, "is not inside screen.png, which is 2000x1000"),
                contains(two, "crop: takes exactly one image path"),
                contains(twice, "option crop: is given twice"),
                contains(unknown, "unknown option zoom:"),
            ),
            (
                "Loaded 1 image(s) into context: screen.png\n\
                 As sent (map coordinates back to the file as each line says):\n\
                 - screen.png: region x=100 y=50 w=300 h=250 of the original 2000x1000; shown at \
                 300x250 PNG; original coordinates are (100 + X, 50 + Y)"
                    .to_string(),
                ImageFormat::Png,
                true,
                (true, 0),
                (true, 0),
                (true, 0),
                (true, 0),
            )
        );
    }

    /// A PDF's page is rendered by poppler, named `page N of M` with its
    /// resolution, and attached as an image of that page (page 2 of three
    /// pages that each fill a different third in black); a page past the
    /// last attaches nothing; `ask:` shows the page to a model instead.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_pdf_page_is_rendered_named_and_attached() {
        let missing: Vec<&str> = ["pdftoppm", "pdfinfo"]
            .into_iter()
            .filter(|program| crate::platform::process::find_program(program).is_none())
            .collect();
        if !missing.is_empty() {
            eprintln!(
                "skipped: poppler's {} not on PATH (CI installs poppler-utils)",
                missing.join(" and ")
            );
            return;
        }
        // Three 300x200 pt pages; page k fills the k-th third.
        let mut objects = vec![
            "<< /Type /Catalog /Pages 2 0 R >>".to_string(),
            "<< /Type /Pages /Kids [3 0 R 5 0 R 7 0 R] /Count 3 >>".to_string(),
        ];
        for page in 0..3 {
            let content = format!("0 g {} 0 100 200 re f", 100 * page);
            objects.push(format!(
                "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 200] /Contents {} 0 R >>",
                4 + 2 * page
            ));
            objects.push(format!(
                "<< /Length {} >>\nstream\n{content}\nendstream",
                content.len()
            ));
        }
        let mut pdf = b"%PDF-1.4\n".to_vec();
        let mut offsets = Vec::new();
        for (index, object) in objects.iter().enumerate() {
            offsets.push(pdf.len());
            pdf.extend(format!("{} 0 obj\n{object}\nendobj\n", index + 1).as_bytes());
        }
        let xref = pdf.len();
        pdf.extend(format!("xref\n0 {}\n0000000000 65535 f \n", objects.len() + 1).as_bytes());
        for offset in offsets {
            pdf.extend(format!("{offset:010} 00000 n \n").as_bytes());
        }
        pdf.extend(
            format!(
                "trailer\n<< /Size {} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n",
                objects.len() + 1
            )
            .as_bytes(),
        );
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("doc.pdf"), pdf).unwrap();

        let second = run(
            dir.path(),
            &["text", "image"],
            r#"(display (attach-image "doc.pdf" pages: 2))"#,
        )
        .await;
        let past = run(
            dir.path(),
            &["text", "image"],
            r#"(attach-image "doc.pdf" pages: (list 1 4))"#,
        )
        .await;
        let (asked, ask_requests) = run_asking(
            dir.path(),
            &["text", "image"],
            r#"(display (attach-image "doc.pdf" pages: 2 ask: "Which third is black?"))"#,
        )
        .await;
        let (page, format) = decoded(&second.attachments[0]);
        let shade = |x: u32| page.to_rgb8().get_pixel(x, 200).0;
        assert_eq!(
            (
                second.stdout,
                second.attachments.len(),
                format,
                page.dimensions(),
                [shade(100), shade(312), shade(520)],
                past.error.map(|error| error
                    .evalue
                    .contains("doc.pdf has 3 page(s); pages: asks for page 4")),
                past.attachments.len(),
                asked.stdout,
                ask_requests
                    .iter()
                    .map(|request| (
                        request["images"].as_array().map(Vec::len),
                        request["question"].clone()
                    ))
                    .collect::<Vec<_>>(),
            ),
            (
                "Loaded 1 image(s) into context: doc.pdf page 2 of 3\n\
                 As sent (map coordinates back to the file as each line says):\n\
                 - doc.pdf page 2 of 3: rendered at 150 dpi as 625x417 PNG"
                    .to_string(),
                1,
                ImageFormat::Png,
                (625, 417),
                [[255, 255, 255], [0, 0, 0], [255, 255, 255]],
                Some(true),
                0,
                "A red square.\n\nAs v/see was shown them (map coordinates back to the file as \
                 each line says):\n- doc.pdf page 2 of 3: rendered at 150 dpi as 625x417 PNG"
                    .to_string(),
                vec![(Some(1), json!("Which third is black?"))],
            )
        );
    }

    /// More than ten PDF pages in a call, by one `pages:` or over several
    /// PDFs, and `pages:` on a file that is not a PDF, are refused before
    /// any page renders or anything attaches.
    #[tokio::test(flavor = "multi_thread")]
    async fn too_many_pages_and_pages_of_an_image_are_refused() {
        let dir = tempfile::tempdir().unwrap();
        // Not renderable: a refusal that reached poppler would say so instead.
        std::fs::write(dir.path().join("doc.pdf"), b"%PDF-1.4\n").unwrap();
        screenshot(400, 300)
            .save_with_format(dir.path().join("shot.png"), ImageFormat::Png)
            .unwrap();
        let refused = |code: &'static str| {
            let dir = dir.path().to_path_buf();
            async move {
                let result = run(&dir, &["text", "image"], code).await;
                (
                    result.error.map(|error| error.evalue),
                    result.attachments.len(),
                )
            }
        };
        let contains = |(error, attached): (Option<String>, usize), needle: &str| {
            (error.is_some_and(|error| error.contains(needle)), attached)
        };
        let range = refused(r#"(attach-image "doc.pdf" pages: "1-11")"#).await;
        let two = refused(r#"(attach-image "doc.pdf" "doc.pdf" pages: "1-6")"#).await;
        let image = refused(r#"(attach-image "shot.png" pages: 1)"#).await;
        assert_eq!(
            (
                contains(
                    range,
                    "pages: asks for 11 pages; one call attaches at most 10"
                ),
                contains(two, "this call asks for 12 PDF pages"),
                contains(
                    image,
                    "pages: picks pages of a PDF, and shot.png is not a PDF"
                ),
            ),
            ((true, 0), (true, 0), (true, 0))
        );
    }
}
