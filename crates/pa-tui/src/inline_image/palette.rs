//! The sixel palette: an image's own colours, up to the 256 registers a sixel terminal holds,
//! and the register each pixel paints with. An image of at most 256 distinct opaque colours
//! keeps them exactly; a richer one is reduced by median cut over a 5-bit-per-channel colour
//! histogram, and its pixels are mapped with Floyd–Steinberg error diffusion, so gradients
//! dither instead of banding. Runs on the decode worker only.
//!
//! The cost is linear in the pixels (one histogram pass, one diffusion pass) plus at most
//! 32,768 histogram buckets cut 256 ways; the nearest-register search is cached per 5-bit
//! colour, so a full-screen picture never compares each pixel against every register.

use std::collections::BTreeSet;

use super::raster::Rgba;

/// The registers a sixel terminal holds.
pub(crate) const MAX_COLORS: usize = 256;

/// Bits per channel the histogram (and the nearest-register cache) keep.
const HISTOGRAM_BITS: u32 = 5;

/// A pixel paints when its alpha is at least half.
fn opaque(pixel: [u8; 4]) -> bool {
    pixel[3] >= 128
}

/// One image's palette and the register of each pixel (`None`: transparent, left unpainted).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Indexed {
    pub(crate) palette: Vec<[u8; 3]>,
    pub(crate) indices: Vec<Option<u8>>,
}

/// Build `image`'s palette and map its pixels to it.
pub(crate) fn quantize(image: &Rgba) -> Indexed {
    let mut exact: BTreeSet<[u8; 3]> = BTreeSet::new();
    for pixel in image.pixels.iter().filter(|pixel| opaque(**pixel)) {
        exact.insert([pixel[0], pixel[1], pixel[2]]);
        if exact.len() > MAX_COLORS {
            break;
        }
    }
    if exact.len() <= MAX_COLORS {
        let palette: Vec<[u8; 3]> = exact.into_iter().collect();
        let indices = image
            .pixels
            .iter()
            .map(|pixel| {
                opaque(*pixel).then(|| {
                    let rgb = [pixel[0], pixel[1], pixel[2]];
                    // The palette holds every opaque colour, sorted.
                    palette.binary_search(&rgb).map_or(0, |at| at as u8)
                })
            })
            .collect();
        return Indexed { palette, indices };
    }
    let palette = median_cut(image);
    let indices = diffuse(image, &palette);
    Indexed { palette, indices }
}

/// One histogram bucket: its pixel count and the channel sums of its pixels.
#[derive(Debug, Clone, Copy)]
struct Bucket {
    key: [u8; 3],
    count: u64,
    sum: [u64; 3],
}

fn bucket_key(r: u8, g: u8, b: u8) -> [u8; 3] {
    let shift = 8 - HISTOGRAM_BITS;
    [r >> shift, g >> shift, b >> shift]
}

/// The palette of a many-coloured image: the histogram's buckets cut into at most
/// [`MAX_COLORS`] boxes, each box's colour the mean of its pixels.
fn median_cut(image: &Rgba) -> Vec<[u8; 3]> {
    let side = 1usize << HISTOGRAM_BITS;
    let mut histogram = vec![(0u64, [0u64; 3]); side * side * side];
    for pixel in image.pixels.iter().filter(|pixel| opaque(**pixel)) {
        let [r, g, b] = bucket_key(pixel[0], pixel[1], pixel[2]);
        let slot = &mut histogram[(usize::from(r) * side + usize::from(g)) * side + usize::from(b)];
        slot.0 += 1;
        slot.1[0] += u64::from(pixel[0]);
        slot.1[1] += u64::from(pixel[1]);
        slot.1[2] += u64::from(pixel[2]);
    }
    let buckets: Vec<Bucket> = histogram
        .iter()
        .enumerate()
        .filter(|(_, (count, _))| *count > 0)
        .map(|(index, (count, sum))| Bucket {
            key: [
                (index / (side * side)) as u8,
                (index / side % side) as u8,
                (index % side) as u8,
            ],
            count: *count,
            sum: *sum,
        })
        .collect();
    let mut boxes: Vec<Vec<Bucket>> = vec![buckets];
    while boxes.len() < MAX_COLORS {
        // Split the box whose widest channel range, weighted by its pixels, is largest: a
        // populous wide box costs the most colour error.
        let Some((at, channel)) = boxes
            .iter()
            .enumerate()
            .filter(|(_, candidate)| candidate.len() > 1)
            .map(|(at, candidate)| {
                let (channel, range) = widest_channel(candidate);
                let population: u64 = candidate.iter().map(|bucket| bucket.count).sum();
                (at, channel, u64::from(range) * population)
            })
            .max_by_key(|(at, _, score)| (*score, std::cmp::Reverse(*at)))
            .filter(|(_, _, score)| *score > 0)
            .map(|(at, channel, _)| (at, channel))
        else {
            break;
        };
        let mut split = boxes.swap_remove(at);
        split.sort_by_key(|bucket| (bucket.key[channel], bucket.key));
        let total: u64 = split.iter().map(|bucket| bucket.count).sum();
        let mut running = 0;
        let mut cut = 1;
        for (index, bucket) in split.iter().enumerate() {
            running += bucket.count;
            if running * 2 >= total {
                cut = (index + 1).clamp(1, split.len() - 1);
                break;
            }
        }
        let upper = split.split_off(cut);
        boxes.push(split);
        boxes.push(upper);
    }
    let mut palette: Vec<[u8; 3]> = boxes
        .iter()
        .map(|members| {
            let count: u64 = members
                .iter()
                .map(|bucket| bucket.count)
                .sum::<u64>()
                .max(1);
            let mean = |channel: usize| {
                (members
                    .iter()
                    .map(|bucket| bucket.sum[channel])
                    .sum::<u64>()
                    / count) as u8
            };
            [mean(0), mean(1), mean(2)]
        })
        .collect();
    palette.sort_unstable();
    palette.dedup();
    palette
}

/// The channel with the widest key range across `members`, and that range.
fn widest_channel(members: &[Bucket]) -> (usize, u8) {
    (0..3)
        .map(|channel| {
            let (low, high) = members.iter().fold((u8::MAX, 0u8), |(low, high), bucket| {
                (low.min(bucket.key[channel]), high.max(bucket.key[channel]))
            });
            (channel, high.saturating_sub(low))
        })
        .max_by_key(|(channel, range)| (*range, std::cmp::Reverse(*channel)))
        .unwrap_or((0, 0))
}

/// The register nearest `rgb` (squared RGB distance; the first of equals).
fn nearest(palette: &[[u8; 3]], rgb: [i32; 3]) -> u8 {
    let mut best = (u32::MAX, 0usize);
    for (index, color) in palette.iter().enumerate() {
        let distance: u32 = (0..3)
            .map(|channel| {
                let delta = rgb[channel] - i32::from(color[channel]);
                delta.unsigned_abs() * delta.unsigned_abs()
            })
            .sum();
        if distance < best.0 {
            best = (distance, index);
        }
    }
    best.1 as u8
}

/// Map each opaque pixel to its register with Floyd–Steinberg error diffusion (7/16 right,
/// 3/16 below-left, 5/16 below, 1/16 below-right); a transparent pixel neither paints nor
/// passes error on.
fn diffuse(image: &Rgba, palette: &[[u8; 3]]) -> Vec<Option<u8>> {
    let width = image.width as usize;
    let side = 1usize << HISTOGRAM_BITS;
    // The nearest register per 5-bit colour, filled on first use (`u16::MAX`: not yet).
    let mut cache = vec![u16::MAX; side * side * side];
    let mut current = vec![[0i32; 3]; width + 2];
    let mut next = vec![[0i32; 3]; width + 2];
    let mut indices = Vec::with_capacity(image.pixels.len());
    for row in image.pixels.chunks(width.max(1)) {
        for (x, pixel) in row.iter().enumerate() {
            if !opaque(*pixel) {
                indices.push(None);
                continue;
            }
            let error = current[x + 1];
            let value = [
                (i32::from(pixel[0]) + error[0]).clamp(0, 255),
                (i32::from(pixel[1]) + error[1]).clamp(0, 255),
                (i32::from(pixel[2]) + error[2]).clamp(0, 255),
            ];
            let [kr, kg, kb] = bucket_key(value[0] as u8, value[1] as u8, value[2] as u8);
            let slot = (usize::from(kr) * side + usize::from(kg)) * side + usize::from(kb);
            let register = match cache[slot] {
                u16::MAX => {
                    let found = nearest(palette, value);
                    cache[slot] = u16::from(found);
                    found
                }
                cached => cached as u8,
            };
            indices.push(Some(register));
            let chosen = palette[usize::from(register)];
            for channel in 0..3 {
                let residual = value[channel] - i32::from(chosen[channel]);
                current[x + 2][channel] += residual * 7 / 16;
                next[x][channel] += residual * 3 / 16;
                next[x + 1][channel] += residual * 5 / 16;
                next[x + 2][channel] += residual / 16;
            }
        }
        std::mem::swap(&mut current, &mut next);
        next.fill([0; 3]);
    }
    indices
}

#[cfg(test)]
mod tests {
    use super::*;

    fn image(width: u32, height: u32, pixels: Vec<[u8; 4]>) -> Rgba {
        Rgba {
            width,
            height,
            pixels,
        }
    }

    /// A two-colour image keeps exactly its two colours (no cube rounding), and its pixels map
    /// to them in place; a transparent pixel stays unpainted.
    #[test]
    fn a_few_colours_are_kept_exactly() {
        let teal = [17, 130, 141, 255];
        let coral = [250, 120, 99, 255];
        let indexed = quantize(&image(2, 2, vec![teal, coral, [0, 0, 0, 0], teal]));
        assert_eq!(
            indexed,
            Indexed {
                palette: vec![[17, 130, 141], [250, 120, 99]],
                indices: vec![Some(0), Some(1), None, Some(0)],
            }
        );
    }

    /// A gradient richer than 256 colours reduces to at most 256 registers, every pixel maps to
    /// one, and the dithered mean stays on the source mean (error diffusion carries the
    /// residual instead of dropping it).
    #[test]
    fn a_rich_gradient_reduces_to_the_register_limit_and_keeps_its_mean() {
        let (width, height) = (512u32, 64u32);
        let pixels: Vec<[u8; 4]> = (0..height)
            .flat_map(|y| {
                (0..width).map(move |x| [(x / 2) as u8, (y * 4) as u8, (x / 2) as u8 ^ 0x5a, 255])
            })
            .collect();
        let source = image(width, height, pixels.clone());
        let indexed = quantize(&source);
        assert!(indexed.palette.len() <= MAX_COLORS);
        let mean =
            |values: &mut dyn Iterator<Item = u64>| values.sum::<u64>() / pixels.len() as u64;
        let source_red = mean(&mut pixels.iter().map(|pixel| u64::from(pixel[0])));
        let mapped_red = mean(
            &mut indexed
                .indices
                .iter()
                .map(|index| u64::from(indexed.palette[usize::from(index.expect("opaque"))][0])),
        );
        assert!(
            source_red.abs_diff(mapped_red) <= 2,
            "source mean {source_red}, dithered mean {mapped_red}"
        );
    }
}
