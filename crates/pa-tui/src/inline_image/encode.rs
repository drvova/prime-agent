//! The pixel protocols' byte sequences: the kitty graphics transmit/place/delete commands,
//! the iTerm2 inline-image OSC, and a sixel encoder. Pure functions; the overlay painter
//! decides when each is written.

use std::fmt::Write as _;

use base64::Engine;

use super::palette;
use super::raster::Rgba;

/// The kitty protocol's payload chunk limit (base64 bytes per APC).
const KITTY_CHUNK: usize = 4096;

/// Transmit a PNG under image `id` without displaying it (`a=t`), chunked; `q=2` keeps the
/// terminal from answering (an answer would arrive as input).
pub(crate) fn kitty_transmit(id: u32, png: &[u8]) -> String {
    let encoded = base64::engine::general_purpose::STANDARD.encode(png);
    let chunks: Vec<&[u8]> = encoded.as_bytes().chunks(KITTY_CHUNK).collect();
    let mut out = String::with_capacity(encoded.len() + chunks.len() * 32);
    for (index, chunk) in chunks.iter().enumerate() {
        let more = u8::from(index + 1 < chunks.len());
        let chunk = std::str::from_utf8(chunk).unwrap_or_default();
        if index == 0 {
            let _ = write!(out, "\x1b_Ga=t,f=100,t=d,i={id},q=2,m={more};{chunk}\x1b\\");
        } else {
            let _ = write!(out, "\x1b_Gm={more};{chunk}\x1b\\");
        }
    }
    out
}

/// Place image `id` at the cursor scaled to `cols` x `rows` cells. Placement 1 of an image is
/// replaced (moved) by the next placement with the same ids; `C=1` keeps the cursor put.
pub(crate) fn kitty_place(id: u32, cols: u16, rows: u16) -> String {
    format!("\x1b_Ga=p,i={id},p=1,c={cols},r={rows},C=1,q=2\x1b\\")
}

/// Remove image `id`'s placement, keeping its data for a later placement.
pub(crate) fn kitty_delete(id: u32) -> String {
    format!("\x1b_Ga=d,d=i,i={id},p=1,q=2\x1b\\")
}

/// The iTerm2 inline image scaled to `cols` x `rows` cells at the cursor.
pub(crate) fn iterm2_inline(png: &[u8], cols: u16, rows: u16) -> String {
    let encoded = base64::engine::general_purpose::STANDARD.encode(png);
    format!(
        "\x1b]1337;File=inline=1;size={};width={cols};height={rows};preserveAspectRatio=0:{encoded}\x07",
        png.len()
    )
}

/// Encode `image` as one sixel DCS string at 1:1 pixel aspect, painted with the image's own
/// palette ([`palette::quantize`]: its exact colours when it has at most 256, else a median-cut
/// palette with error diffusion). Transparent pixels (alpha below half) are left unpainted
/// (`P2 = 1`), so the cells beneath keep their colour. Each six-row band is scanned once: the
/// band's pixels are binned per register, then each register present in the band is written.
pub(crate) fn sixel(image: &Rgba) -> String {
    let (width, height) = (image.width as usize, image.height as usize);
    let indexed = palette::quantize(image);
    let mut out = format!("\x1bP0;1;0q\"1;1;{width};{height}");
    let percent = |channel: u8| (u32::from(channel) * 100 + 127) / 255;
    for (index, [r, g, b]) in indexed.palette.iter().enumerate() {
        let _ = write!(
            out,
            "#{index};2;{};{};{}",
            percent(*r),
            percent(*g),
            percent(*b)
        );
    }
    // One row of sixel bits per register, reused across bands; `present` lists the registers
    // the current band paints, in first-seen order.
    let mut bits = vec![vec![0u8; width]; indexed.palette.len()];
    let mut present: Vec<usize> = Vec::with_capacity(indexed.palette.len());
    let mut seen = vec![false; indexed.palette.len()];
    for band in 0..height.div_ceil(6) {
        for bit in 0..6 {
            let y = band * 6 + bit;
            if y >= height {
                break;
            }
            for x in 0..width {
                if let Some(register) = indexed.indices[y * width + x] {
                    let register = usize::from(register);
                    let row = &mut bits[register];
                    if !seen[register] {
                        seen[register] = true;
                        present.push(register);
                    }
                    row[x] |= 1 << bit;
                }
            }
        }
        present.sort_unstable();
        for (order, register) in present.iter().enumerate() {
            if order > 0 {
                out.push('$');
            }
            let _ = write!(out, "#{register}");
            push_runs(&mut out, &bits[*register]);
            bits[*register].iter_mut().for_each(|cell| *cell = 0);
            seen[*register] = false;
        }
        present.clear();
        out.push('-');
    }
    out.push_str("\x1b\\");
    out
}

/// Append one colour's band row run-length encoded (`!<count><char>` for repeats past 3).
fn push_runs(out: &mut String, bits: &[u8]) {
    let mut index = 0;
    while index < bits.len() {
        let value = bits[index];
        let run = bits[index..]
            .iter()
            .take_while(|&&next| next == value)
            .count();
        let glyph = char::from(0x3f + value);
        if run > 3 {
            let _ = write!(out, "!{run}{glyph}");
        } else {
            for _ in 0..run {
                out.push(glyph);
            }
        }
        index += run;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn kitty_transmits_in_chunks_and_places_by_id() {
        let png = vec![7u8; 4000];
        let transmit = kitty_transmit(9, &png);
        let encoded = base64::engine::general_purpose::STANDARD.encode(&png);
        assert_eq!(
            transmit,
            format!(
                "\x1b_Ga=t,f=100,t=d,i=9,q=2,m=1;{}\x1b\\\x1b_Gm=0;{}\x1b\\",
                &encoded[..4096],
                &encoded[4096..]
            )
        );
        assert_eq!(
            kitty_place(9, 12, 4),
            "\x1b_Ga=p,i=9,p=1,c=12,r=4,C=1,q=2\x1b\\"
        );
        assert_eq!(kitty_delete(9), "\x1b_Ga=d,d=i,i=9,p=1,q=2\x1b\\");
    }

    #[test]
    fn sixel_encodes_colour_registers_bands_and_runs() {
        // 5 x 7: red everywhere but one transparent pixel at (0, 6) - two bands, the second
        // holding only the bottom row.
        let mut pixels = vec![[255, 0, 0, 255]; 35];
        pixels[30] = [0, 0, 0, 0];
        let image = Rgba {
            width: 5,
            height: 7,
            pixels,
        };
        // The image's one colour is register 0, exactly red. Band 1: all six rows set (`~`)
        // five times; band 2: bit 0 set for x = 1..5 only.
        assert_eq!(
            sixel(&image),
            "\x1bP0;1;0q\"1;1;5;7#0;2;100;0;0#0!5~-#0?!4@-\x1b\\"
        );
    }
}
