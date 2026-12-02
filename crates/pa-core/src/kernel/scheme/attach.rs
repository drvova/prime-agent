//! `(attach-image path ... #:crop (list x y w h))`: image files loaded into
//! the model's context as attachments of the running cell.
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
//! - `#:crop` attaches one region of one image, in the original's pixels, at
//!   full detail (fitted only if the region itself is past [`MAX_EDGE`]).
//!
//! Each image that was changed gets a line in the reply saying what was sent
//! and how its coordinates map back to the file (`multiply coordinates by N`,
//! or the region's offset), so a measurement or a click position read off the
//! attachment is right. Decoding and encoding are the `image` crate's.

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

/// The region `#:crop` names, in the original's pixels.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct Crop {
    x: u32,
    y: u32,
    width: u32,
    height: u32,
}

impl Crop {
    /// The region of `#:crop (list x y w h)`, as the cell passed it.
    ///
    /// # Errors
    ///
    /// Not four non-negative integers, or an empty region.
    pub(super) fn parse(value: &Value) -> anyhow::Result<Option<Self>> {
        let wrong = || {
            anyhow!(
                "attach-image: #:crop takes (list x y w h): four whole numbers of pixels, x and y \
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
        }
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

/// One image as it is sent: its attachment, the reply's line about it (none
/// when it is sent as the file is), and its facts.
struct Prepared {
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
             pixels or more; crop a region with #:crop or resize it first",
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
        attachment: KernelAttachment {
            mime_type: encoded.mime_type.to_string(),
            data: encoded.data,
        },
        note: Some(format!("{shown}: {}", parts.join("; "))),
        facts,
    })
}

/// Attach each of `paths` to `cell` (the one path's `crop` region when
/// given): a line naming what was loaded and how each changed image maps
/// back to its file, and the images' facts.
///
/// # Errors
///
/// A path that is not a string, not a regular file, too large, not one of
/// the four formats, not decodable, or not compressible to the limit; a crop
/// with more than one path, or outside its image. Nothing is attached then.
pub(super) fn attach(
    cell: &CellHandle,
    paths: &[Value],
    crop: Option<Crop>,
) -> anyhow::Result<(Value, Vec<ImageFact>)> {
    if crop.is_some() && paths.len() != 1 {
        bail!("attach-image: #:crop takes exactly one image path");
    }
    let cwd = cell.session().cwd.to_string_lossy().into_owned();
    let mut prepared = Vec::new();
    let mut named = Vec::new();
    for path in paths {
        let shown = path
            .as_str()
            .ok_or_else(|| anyhow!("attach-image: each path must be a string"))?;
        let file = PathBuf::from(resolve_to_cwd(shown, &cwd));
        if !file.is_file() {
            bail!("attach-image: {shown} is not an existing regular file");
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
                "attach-image: {shown} is not a supported image (PNG, JPEG, GIF, WebP). Only images \
can be loaded into context; read other files with (fs-read path) or (bash command)."
            );
        };
        let unreadable = || {
            format!(
                "attach-image: {shown} is not a readable supported image (PNG, JPEG, GIF, WebP)"
            )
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
        let one = if crop.is_none() && within {
            Prepared {
                attachment: KernelAttachment {
                    mime_type: format.to_mime_type().to_string(),
                    data: base64(&bytes),
                },
                note: None,
                facts: vec![ImageFact::Original],
            }
        } else {
            image.apply_orientation(orientation);
            let original = image.dimensions();
            if let Some(region) = crop {
                let inside = u64::from(region.x) + u64::from(region.width) <= u64::from(original.0)
                    && u64::from(region.y) + u64::from(region.height) <= u64::from(original.1);
                if !inside {
                    bail!(
                        "attach-image: #:crop (list {} {} {} {}) is not inside {shown}, which is \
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
            encode_fitted(shown, &image, original, crop, animated)?
        };
        prepared.push(one);
        named.push(shown);
    }
    let count = prepared.len();
    let mut notes = Vec::new();
    let mut facts = Vec::new();
    for one in prepared {
        cell.record(CellRecord::Attachment(one.attachment));
        notes.extend(one.note);
        facts.extend(one.facts);
    }
    let mut message = format!("Loaded {count} image(s) into context: {}", named.join(", "));
    if !notes.is_empty() {
        message.push_str("\nAs sent (map coordinates back to the file as each line says):\n- ");
        message.push_str(&notes.join("\n- "));
    }
    Ok((json!(message), facts))
}

#[cfg(test)]
mod tests {
    use base64::Engine as _;
    use image::{GenericImageView, ImageFormat, Rgba, RgbaImage};
    use serde_json::json;

    use crate::kernel::scheme::engine::on_each_engine;
    use crate::kernel::scheme::{SchemeEngine, SchemeKernelProvisioner};
    use crate::kernel::shared::{host_handler, HostRequestHandlers, HostRequestPayload};
    use crate::tools::kernel_cell::{
        ExecuteResult, KernelAttachment, KernelExecuteOptions, KernelProvisioner,
    };

    /// One cell in a kernel working in `dir` whose model takes `input`.
    async fn run(
        engine: SchemeEngine,
        dir: &std::path::Path,
        input: &[&str],
        code: &str,
    ) -> ExecuteResult {
        let model = json!({"id": "p/m", "input": input});
        let mut handlers = HostRequestHandlers::new();
        handlers.register(
            "model.info",
            host_handler(move |_payload: HostRequestPayload| {
                let model = model.clone();
                async move { Ok(model) }
            }),
        );
        SchemeKernelProvisioner::new_on(engine, handlers, dir)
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
            .unwrap()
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

    on_each_engine! {
    /// An image within the limits is sent as its file; a large screenshot is
    /// fitted and sent as PNG and a large photo as JPEG; a large translucent
    /// one stays PNG with its transparency; a tiny one is scaled up and
    /// padded; each changed one says how its coordinates map back. A file
    /// that is not an image, or a model that takes none, attaches nothing.
    async fn images_are_fitted_encoded_padded_and_described(engine) {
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
            engine,
            dir.path(),
            &["text", "image"],
            r#"(display (attach-image "within.png" "screen.png" "photo.png" "wide.png" "tiny.png"))"#,
        )
        .await;
        let mixed = run(
            engine,
            dir.path(),
            &["text", "image"],
            r#"(attach-image "within.png" "notes.txt")"#,
        )
        .await;
        let blind = run(engine, dir.path(), &["text"], r#"(attach-image "within.png")"#).await;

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
                refused(blind, "p/m does not take images"),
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
                (true, Vec::new()),
            )
        );
    }
    }

    on_each_engine! {
    /// `#:crop` sends one region of one image at its own pixels and names the
    /// offset; a region outside the image, a crop of two images, a crop given
    /// twice and an option the function does not take are refused.
    async fn a_crop_sends_its_region_at_full_detail_and_bad_crops_are_refused(engine) {
        let dir = tempfile::tempdir().unwrap();
        let source = screenshot(2000, 1000);
        source
            .save_with_format(dir.path().join("screen.png"), ImageFormat::Png)
            .unwrap();
        let region = run(
            engine,
            dir.path(),
            &["text", "image"],
            r#"(display (attach-image "screen.png" #:crop (list 100 50 300 250)))"#,
        )
        .await;
        let (shown, format) = decoded(&region.attachments[0]);
        let expected = image::imageops::crop_imm(&source, 100, 50, 300, 250).to_image();
        let errors = |code: &str| {
            let dir = dir.path().to_path_buf();
            let code = code.to_string();
            async move {
                let result = run(engine, &dir, &["text", "image"], &code).await;
                (
                    result.error.map(|error| error.evalue),
                    result.attachments.len(),
                )
            }
        };
        let outside = errors(r#"(attach-image "screen.png" #:crop (list 1900 0 200 100))"#).await;
        let two = errors(r#"(attach-image "screen.png" "screen.png" #:crop (list 0 0 300 300))"#).await;
        let twice =
            errors(r#"(attach-image "screen.png" #:crop (list 0 0 9 9) #:crop (list 0 0 9 9))"#).await;
        let unknown = errors(r#"(attach-image "screen.png" #:zoom 2)"#).await;
        let contains = |(error, attached): (Option<String>, usize), needle: &str| {
            (error.is_some_and(|error| error.contains(needle)), attached)
        };
        assert_eq!(
            (
                region.stdout,
                format,
                shown.to_rgba8() == expected,
                contains(outside, "is not inside screen.png, which is 2000x1000"),
                contains(two, "#:crop takes exactly one image path"),
                contains(twice, "option #:crop is given twice"),
                contains(unknown, "unknown option #:zoom"),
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
    }
}
