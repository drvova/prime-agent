//! The full-screen image viewer: a click on an inline image's cells opens it at the largest
//! size the terminal fits, through the same pipeline as the transcript (the half-block cells as
//! the base layer, the active protocol's picture over them). The frame is the viewer alone
//! while it is open; the transcript keeps its scroll state underneath, and the pixel overlay
//! takes the transcript's pictures back as this frame replaces them (and the viewer's on close).

use ratatui::style::Style;

use super::frame::pad_row;
use super::AgentView;
use crate::theme::ThemeColor;
use crate::{Line, Span};

/// The viewer's footer: how to close it.
pub(crate) const VIEWER_HINT: &str = "Esc, q or a click closes the image";
/// The footer while the full-size rendering is still on the decode worker.
const VIEWER_LOADING: &str = "Loading the full-size image...";
/// The note shown when the image left the store before the viewer opened it.
const VIEWER_GONE: &str = "This image is no longer loaded";

impl AgentView {
    /// Compose the viewer frame for image `image`: the picture centred above a one-row footer.
    /// Opening never waits on the decode: the rows paint blank until the worker's rendering
    /// arrives and the frame repaints.
    pub(super) fn render_image_viewer(
        &mut self,
        image: u64,
        width: usize,
        height: usize,
    ) -> Vec<Line> {
        let body = height.saturating_sub(1);
        let mut frame: Vec<Line> = Vec::with_capacity(height);
        let footer =
            if let Some(geometry) = crate::inline_image::viewer_geometry(image, width, body) {
                let (cols, rows) = (usize::from(geometry.cols), usize::from(geometry.rows));
                let top = (body - rows) / 2;
                let left = " ".repeat((width - cols) / 2);
                frame.extend((0..top).map(|_| Vec::new()));
                for mut row in crate::inline_image::viewer_rows(image, geometry, Style::default()) {
                    row.insert(0, Span::raw(left.clone()));
                    frame.push(row);
                }
                if crate::inline_image::viewer_ready(image, geometry) {
                    VIEWER_HINT
                } else {
                    VIEWER_LOADING
                }
            } else {
                frame.extend((0..body / 2).map(|_| Vec::new()));
                frame.push(vec![Span::styled(
                    VIEWER_GONE.to_string(),
                    self.theme.fg_style(ThemeColor::Muted),
                )]);
                VIEWER_HINT
            };
        frame.resize_with(body, Vec::new);
        let protocol = crate::inline_image::active_protocol();
        let visible = crate::inline_image::resolve_rows(
            &mut frame,
            protocol,
            crate::inline_image::OnMiss::Render,
        );
        self.image_placements = visible
            .into_iter()
            .map(|image| crate::inline_image::overlay::Placement {
                key: image.key,
                row: u16::try_from(image.top).unwrap_or(u16::MAX),
                col: u16::try_from(image.col).unwrap_or(u16::MAX),
                rendered: image.rendered,
            })
            .collect();
        frame.push(vec![Span::styled(
            footer.to_string(),
            self.theme.fg_style(ThemeColor::Dim),
        )]);
        let frame: Vec<Line> = frame.into_iter().map(|row| pad_row(row, width)).collect();
        self.frame_rows = frame.len();
        frame
    }
}
