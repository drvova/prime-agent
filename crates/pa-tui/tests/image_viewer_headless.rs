//! Headless e2e for the full-screen image viewer: a plain click on an inline image's cells opens
//! it at the largest size the terminal fits, with its closing hint, and Esc puts the transcript
//! back.
#![cfg(unix)]
#![warn(clippy::allow_attributes_without_reason)]

mod support;

use base64::Engine;
use pa_tui::interactive::{run_interactive, HeadlessPlan, HeadlessStep, UiMode};
use serde_json::{json, Value};

use support::{
    attach_response, create_response, detach_response, options, serve_connection,
    session_stats_response, write_json, MockSupervisor, Request,
};

const HINT: &str = "Esc, q or a click closes the image";
/// The half-block glyph every rendered image row paints with.
const HALF_BLOCK: char = '\u{2580}';
const WIDTH: u16 = 100;
const HEIGHT: u16 = 30;

/// A 96 x 48 PNG of four coloured quadrants.
fn png_payload() -> String {
    let image = image::RgbaImage::from_fn(96, 48, |x, y| match (x < 48, y < 24) {
        (true, true) => image::Rgba([220, 40, 40, 255]),
        (false, true) => image::Rgba([40, 200, 60, 255]),
        (true, false) => image::Rgba([40, 70, 220, 255]),
        (false, false) => image::Rgba([240, 220, 30, 255]),
    });
    let mut png = Vec::new();
    image::DynamicImage::ImageRgba8(image)
        .write_to(&mut std::io::Cursor::new(&mut png), image::ImageFormat::Png)
        .expect("encode the fixture PNG");
    base64::engine::general_purpose::STANDARD.encode(png)
}

/// The attach result: one user prompt carrying the image.
fn attach_data(id: &str) -> Value {
    let mut response = attach_response(id, "image viewer session");
    response["data"]["snapshot"]["messages"] = json!([{
        "role": "user",
        "content": [
            { "type": "text", "text": "look at this" },
            { "type": "image", "data": png_payload(), "mimeType": "image/png" },
        ],
        "timestamp": 1u64,
    }]);
    response
}

impl MockSupervisor {
    fn serve(self) {
        let (stream, _) = self.listener.accept().expect("accept");
        serve_connection(stream, &[], |writer, Request { id, kind, .. }| {
            match kind {
                "create" => write_json(writer, &create_response(id)),
                "attach" => write_json(writer, &attach_data(id)),
                "get_session_stats" => write_json(writer, &session_stats_response(id)),
                "detach" => write_json(writer, &detach_response(id)),
                _ => return false,
            }
            true
        });
    }
}

fn run_plan(steps: Vec<HeadlessStep>) -> Vec<String> {
    let dir = tempfile::TempDir::new().expect("temp dir");
    let socket = dir.path().join("tui.sock");
    let supervisor = MockSupervisor::bind(&socket);
    let handle = std::thread::spawn(move || supervisor.serve());
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("tokio runtime");
    let plan = HeadlessPlan {
        steps,
        width: WIDTH,
        height: HEIGHT,
    };
    let outcome = runtime
        .block_on(run_interactive(options(socket), UiMode::Headless(plan)))
        .expect("interactive run");
    let _ = handle.join();
    outcome.frames
}

/// The rows of `frame` an image paints (half-block cells), as (row, first column).
fn image_rows(frame: &str) -> Vec<(usize, usize)> {
    frame
        .split('\n')
        .enumerate()
        .filter_map(|(row, line)| {
            let byte = line.find(HALF_BLOCK)?;
            Some((
                row,
                line[..byte].chars().map(pa_tui::width::char_width).sum(),
            ))
        })
        .collect()
}

fn wait_render(needle: &str) -> HeadlessStep {
    HeadlessStep::WaitRender {
        needle: needle.to_string(),
        timeout_ms: 10_000,
    }
}

#[test]
fn a_click_on_an_image_opens_it_full_screen_and_esc_closes_it() {
    // The half-block protocol renders the same in every terminal the test runs under.
    std::env::set_var("PRIME_AGENT_IMAGE_PROTOCOL", "halfblock");
    let half_block = HALF_BLOCK.to_string();
    // The transcript's inline image: its cells' first row and column.
    let settled = run_plan(vec![
        HeadlessStep::WaitIdle { timeout_ms: 30_000 },
        wait_render(&half_block),
    ]);
    let inline = settled
        .iter()
        .rev()
        .map(|frame| image_rows(frame))
        .find(|rows| !rows.is_empty())
        .expect("the inline image rendered");
    let (row, col) = inline[0];
    let press = format!("\x1b[<0;{};{}M", col + 2, row + 1);
    let release = format!("\x1b[<0;{};{}m", col + 2, row + 1);
    let frames = run_plan(vec![
        HeadlessStep::WaitIdle { timeout_ms: 30_000 },
        wait_render(&half_block),
        HeadlessStep::Mouse(press),
        HeadlessStep::Mouse(release),
        wait_render(HINT),
        HeadlessStep::Key(crossterm::event::KeyEvent::new(
            crossterm::event::KeyCode::Esc,
            crossterm::event::KeyModifiers::NONE,
        )),
        HeadlessStep::WaitGone {
            needle: HINT.to_string(),
            timeout_ms: 10_000,
        },
    ]);
    // The viewer's frame: the image fills the height above the hint (it is twice as wide as
    // tall, so at 96 source columns it is 24 rows of the 29 above the footer).
    let viewer = frames
        .iter()
        .filter(|frame| frame.contains(HINT))
        .max_by_key(|frame| image_rows(frame).len())
        .expect("the click opened the viewer");
    let last_row = viewer.split('\n').count() - 1;
    assert_eq!(
        (
            image_rows(viewer).len(),
            viewer.split('\n').nth(last_row).map(str::trim),
        ),
        (24, Some(HINT)),
        "the viewer shows the image full-screen above its hint:\n{viewer}"
    );
    let last = frames.last().expect("frames rendered");
    assert_eq!(
        (last.contains(HINT), image_rows(last).len()),
        (false, inline.len()),
        "Esc put the transcript back with its inline image:\n{last}"
    );
}
