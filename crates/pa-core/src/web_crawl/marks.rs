//! Set-of-marks for `web-read #:save path #:marks #t`: the page's visible
//! interactive elements, read from its DOM just before the screenshot, each
//! drawn on the PNG as a numbered box, and returned as the legend a model
//! names an element by ("mark 7") instead of guessing pixel coordinates.
//!
//! An element is marked when it is a link, button, form control, summary,
//! one with an interactive ARIA role, `[onclick]` or `[contenteditable]`,
//! has a box of at least one pixel inside the captured area, is visible
//! (`checkVisibility`), is not inside an element already marked, and, when
//! its centre is in the viewport, is not covered there by another element.
//! At most [`MAX_MARKS`], in document order. Boxes are in screenshot pixels
//! (CSS pixels times the device pixel ratio; the page's, for a full-page
//! capture). A label sits above its box's top-left corner, else at the
//! first of a few other corners it does not cover an earlier label at.

use std::io::Cursor;

use anyhow::Context;
use image::{ImageFormat, Rgba, RgbaImage};
use serde::Deserialize;

/// The most elements one screenshot marks.
pub(super) const MAX_MARKS: usize = 150;

/// The page function that lists the marks: `(fullPage, limit) => [{tag,
/// role, name, href, selector, left, top, width, height}]`. `role` is the
/// ARIA role, else an input's type; `name` its accessible name or text, cut
/// at 80 characters (never an input's typed value, only a button's label);
/// `selector` a CSS path that finds it again.
pub(super) const COLLECT: &str = r#"(fullPage, limit) => {
  const wanted = 'a[href],button,input:not([type=hidden]),select,textarea,summary,[role=button],[role=link],[role=checkbox],[role=radio],[role=switch],[role=tab],[role=menuitem],[role=option],[onclick],[contenteditable=""],[contenteditable=true]';
  const ratio = window.devicePixelRatio || 1;
  const offsetX = fullPage ? window.scrollX : 0;
  const offsetY = fullPage ? window.scrollY : 0;
  const viewWidth = window.innerWidth;
  const viewHeight = window.innerHeight;
  const areaWidth = fullPage ? document.documentElement.scrollWidth : viewWidth;
  const areaHeight = fullPage ? document.documentElement.scrollHeight : viewHeight;
  const unique = (node) => node.id && document.querySelectorAll('#' + CSS.escape(node.id)).length === 1;
  const path = (element) => {
    const parts = [];
    for (let node = element; node && node.nodeType === 1 && node !== document.documentElement; node = node.parentElement) {
      if (unique(node)) {
        parts.unshift('#' + CSS.escape(node.id));
        break;
      }
      let index = 1;
      for (let sibling = node.previousElementSibling; sibling; sibling = sibling.previousElementSibling) {
        if (sibling.tagName === node.tagName) index++;
      }
      parts.unshift(node.tagName.toLowerCase() + ':nth-of-type(' + index + ')');
    }
    return parts.join(' > ');
  };
  const marked = [];
  const marks = [];
  for (const element of document.querySelectorAll(wanted)) {
    if (marks.length >= limit) break;
    if (marked.some((outer) => outer.contains(element))) continue;
    const rect = element.getBoundingClientRect();
    if (rect.width < 1 || rect.height < 1) continue;
    if (!element.checkVisibility({ opacityProperty: true, visibilityProperty: true })) continue;
    const left = rect.left + offsetX;
    const top = rect.top + offsetY;
    if (left + rect.width <= 0 || top + rect.height <= 0 || left >= areaWidth || top >= areaHeight) continue;
    const centerX = rect.left + rect.width / 2;
    const centerY = rect.top + rect.height / 2;
    if (centerX >= 0 && centerY >= 0 && centerX < viewWidth && centerY < viewHeight) {
      const hit = document.elementFromPoint(centerX, centerY);
      if (hit && !element.contains(hit) && !hit.contains(element)) continue;
    }
    const tag = element.tagName.toLowerCase();
    const labelledBy = (element.getAttribute('aria-labelledby') || '').split(/\s+/)
      .map((id) => (id && document.getElementById(id)?.innerText) || '').join(' ').trim();
    const button = tag === 'input' && ['button', 'submit', 'reset'].includes(element.type);
    const name = (element.getAttribute('aria-label') || labelledBy || element.labels?.[0]?.innerText
      || element.getAttribute('alt') || element.getAttribute('title') || element.getAttribute('placeholder')
      || (button ? element.value : '') || element.innerText || element.querySelector('img[alt]')?.alt || '')
      .replace(/\s+/g, ' ').trim();
    marked.push(element);
    marks.push({
      tag,
      role: element.getAttribute('role') || (tag === 'input' ? element.type : null),
      name: Array.from(name).slice(0, 80).join(''),
      href: typeof element.href === 'string' && element.href ? element.href : null,
      selector: path(element),
      left: left * ratio,
      top: top * ratio,
      width: rect.width * ratio,
      height: rect.height * ratio,
    });
  }
  return marks;
}"#;

/// One marked element, as [`COLLECT`] lists it.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub(super) struct Mark {
    pub(super) tag: String,
    pub(super) role: Option<String>,
    pub(super) name: String,
    pub(super) href: Option<String>,
    pub(super) selector: String,
    pub(super) left: f64,
    pub(super) top: f64,
    pub(super) width: f64,
    pub(super) height: f64,
}

/// The colours marks take in turn: distinct on light and dark pages.
const COLOURS: [Rgba<u8>; 5] = [
    Rgba([230, 25, 75, 255]),
    Rgba([0, 110, 200, 255]),
    Rgba([200, 100, 0, 255]),
    Rgba([30, 140, 60, 255]),
    Rgba([145, 30, 180, 255]),
];
/// A label's digits.
const INK: Rgba<u8> = Rgba([255, 255, 255, 255]);
/// A 3x5 bitmap of each digit, one row per entry, the high bit leftmost.
const DIGITS: [[u8; 5]; 10] = [
    [0b111, 0b101, 0b101, 0b101, 0b111],
    [0b010, 0b110, 0b010, 0b010, 0b111],
    [0b111, 0b001, 0b111, 0b100, 0b111],
    [0b111, 0b001, 0b111, 0b001, 0b111],
    [0b101, 0b101, 0b111, 0b001, 0b001],
    [0b111, 0b100, 0b111, 0b001, 0b111],
    [0b111, 0b100, 0b111, 0b101, 0b111],
    [0b111, 0b001, 0b001, 0b001, 0b001],
    [0b111, 0b101, 0b111, 0b101, 0b111],
    [0b111, 0b101, 0b111, 0b001, 0b111],
];
/// Screen pixels per bitmap pixel.
const SCALE: i64 = 2;
/// A box's outline and a label's margin around its digits, in pixels.
const EDGE: i64 = 2;

/// `png` with each of `marks` drawn on it as an outlined box and a label
/// holding its number (its index plus one), re-encoded as a PNG.
///
/// # Errors
///
/// `png` is not a PNG, or the result could not be encoded.
pub(super) fn overlay(png: &[u8], marks: &[Mark]) -> anyhow::Result<Vec<u8>> {
    let mut image = image::load_from_memory_with_format(png, ImageFormat::Png)
        .context("reading the screenshot")?
        .to_rgba8();
    let (width, height) = (i64::from(image.width()), i64::from(image.height()));
    let fill = |image: &mut RgbaImage,
                (left, top, right, bottom): (i64, i64, i64, i64),
                colour: Rgba<u8>| {
        let clamp =
            |value: i64, limit: u32| u32::try_from(value.max(0)).unwrap_or(u32::MAX).min(limit);
        let (columns, rows) = (image.width(), image.height());
        for y in clamp(top, rows)..clamp(bottom, rows) {
            for x in clamp(left, columns)..clamp(right, columns) {
                image.put_pixel(x, y, colour);
            }
        }
    };
    #[expect(
        clippy::cast_possible_truncation,
        reason = "page coordinates are far inside i64; a NaN reads as 0"
    )]
    let boxes: Vec<(i64, i64, i64, i64)> = marks
        .iter()
        .map(|mark| {
            let (left, top) = (mark.left.round() as i64, mark.top.round() as i64);
            (
                left,
                top,
                left + (mark.width.round() as i64).max(1),
                top + (mark.height.round() as i64).max(1),
            )
        })
        .collect();
    for (index, &(left, top, right, bottom)) in boxes.iter().enumerate() {
        let colour = COLOURS[index % COLOURS.len()];
        fill(
            &mut image,
            (left, top, right, (top + EDGE).min(bottom)),
            colour,
        );
        fill(
            &mut image,
            (left, (bottom - EDGE).max(top), right, bottom),
            colour,
        );
        fill(
            &mut image,
            (left, top, (left + EDGE).min(right), bottom),
            colour,
        );
        fill(
            &mut image,
            ((right - EDGE).max(left), top, right, bottom),
            colour,
        );
    }
    let mut placed: Vec<(i64, i64, i64, i64)> = Vec::with_capacity(boxes.len());
    for (index, &(left, top, right, bottom)) in boxes.iter().enumerate() {
        let digits: Vec<usize> = (index + 1)
            .to_string()
            .bytes()
            .map(|digit| usize::from(digit - b'0'))
            .collect();
        let count = i64::try_from(digits.len()).unwrap_or(i64::MAX);
        let label_width = count * 4 * SCALE - SCALE + 2 * EDGE;
        let label_height = 5 * SCALE + 2 * EDGE;
        let at = |(x, y): (i64, i64)| {
            let x = x.min(width - label_width).max(0);
            let y = y.min(height - label_height).max(0);
            (x, y, x + label_width, y + label_height)
        };
        let corners = [
            (left, top - label_height),
            (left, top),
            (left, bottom),
            (right - label_width, top),
        ]
        .map(at);
        let label = corners
            .into_iter()
            .find(|&(x0, y0, x1, y1)| {
                !placed
                    .iter()
                    .any(|&(px0, py0, px1, py1)| x0 < px1 && px0 < x1 && y0 < py1 && py0 < y1)
            })
            .unwrap_or(corners[0]);
        placed.push(label);
        let colour = COLOURS[index % COLOURS.len()];
        fill(&mut image, label, colour);
        let (x0, y0) = (label.0 + EDGE, label.1 + EDGE);
        for (position, &digit) in (0..).zip(&digits) {
            for (row, bits) in (0..).zip(DIGITS[digit]) {
                for column in 0..3 {
                    if bits & (0b100 >> column) != 0 {
                        let x = x0 + (position * 4 + column) * SCALE;
                        let y = y0 + row * SCALE;
                        fill(&mut image, (x, y, x + SCALE, y + SCALE), INK);
                    }
                }
            }
        }
    }
    let mut encoded = Vec::new();
    image
        .write_to(&mut Cursor::new(&mut encoded), ImageFormat::Png)
        .context("encoding the marked screenshot")?;
    Ok(encoded)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mark(left: f64, top: f64, width: f64, height: f64) -> Mark {
        Mark {
            tag: "a".to_string(),
            role: None,
            name: String::new(),
            href: None,
            selector: String::new(),
            left,
            top,
            width,
            height,
        }
    }

    /// Each mark is outlined in its colour with its number on a label above
    /// its box; a label that would cover an earlier one moves inside its box.
    #[test]
    fn marks_are_outlined_and_numbered_without_covering_labels() {
        let white = Rgba([255, 255, 255, 255]);
        let mut blank = Vec::new();
        RgbaImage::from_pixel(100, 60, white)
            .write_to(&mut Cursor::new(&mut blank), ImageFormat::Png)
            .unwrap();
        let marked = overlay(
            &blank,
            &[mark(10.0, 20.0, 30.0, 15.0), mark(10.0, 20.0, 50.0, 30.0)],
        )
        .unwrap();
        let image = image::load_from_memory(&marked).unwrap().to_rgba8();
        let at = |x, y| *image.get_pixel(x, y);
        let (first, second) = (COLOURS[0], COLOURS[1]);
        assert_eq!(
            [
                // Mark 1's label above its box, at (10, 6): its margin, then
                // the top row of "1" (010) from x 12.
                at(11, 7),
                at(12, 8),
                at(14, 8),
                // Mark 2's bottom edge, and the page below it.
                at(40, 49),
                at(40, 55),
                // Mark 2's label inside its box, at (10, 20): the top row of
                // "2" (111).
                at(11, 21),
                at(12, 22),
                at(16, 22),
            ],
            [first, first, INK, second, white, second, INK, INK]
        );
    }
}
