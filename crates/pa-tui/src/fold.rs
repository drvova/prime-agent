//! Collapsible transcript blocks: one header look for every block a click opens and closes on
//! its own (an assistant thinking block, a cell card's edit diffs, a cell card's MCP text
//! results), and the zero-width marker a block's header row carries so a click on that row
//! reaches the block.
//!
//! A collapsed block is one header row, `▸ Title · summary`; an expanded one is `▾ Title`
//! followed by its content. Whether a block shows expanded is the conversation level (Ctrl+O)
//! flipped by the clicks on that block (`AgentView::toggled_blocks`), so the level stays the
//! default and Ctrl+O resets every block to it.
//!
//! The marker is an APC sequence, `ESC _ pa-fold;<block> ESC \`, at the front of the header
//! row; it is zero-width (`width` skips escapes). It lives only in the entry rows the layout
//! caches: the frame compose reads the window's markers into the click surface ([`marks`]) and
//! drops them ([`strip_rows`]) before the rows are painted, and so does every other path rows
//! leave the view by (the exit flush, the inline frame, a selection copy).

use crate::theme::{Theme, ThemeColor};
use crate::{Line, Span};

/// The marker's prefix; the block id and the terminator follow.
const PREFIX: &str = "\x1b_pa-fold;";
/// The APC terminator.
const TERMINATOR: &str = "\x1b\\";

/// The header glyph of a collapsed block.
pub(crate) const COLLAPSED: &str = "\u{25b8}";
/// The header glyph of an expanded block.
pub(crate) const EXPANDED: &str = "\u{25be}";

/// One collapsible block within a chat entry.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub(crate) enum FoldBlock {
    /// The assistant message's thinking block at this position among its thinking blocks.
    Thinking(u16),
    /// A cell card's edit diffs (every edited file of the cell together).
    Diffs,
    /// A cell card's MCP text results (every one of the cell together), rendered as Markdown.
    McpTexts,
}

impl FoldBlock {
    fn encode(self) -> String {
        match self {
            FoldBlock::Thinking(ordinal) => format!("t{ordinal}"),
            FoldBlock::Diffs => "d".to_string(),
            FoldBlock::McpTexts => "m".to_string(),
        }
    }

    fn decode(text: &str) -> Option<Self> {
        match text.split_at_checked(1)? {
            ("t", ordinal) => ordinal.parse().ok().map(FoldBlock::Thinking),
            ("d", "") => Some(FoldBlock::Diffs),
            ("m", "") => Some(FoldBlock::McpTexts),
            _ => None,
        }
    }
}

/// Put `block`'s marker at the front of its header row.
pub(crate) fn mark(line: &mut Line, block: FoldBlock) {
    line.insert(
        0,
        Span::raw(format!("{PREFIX}{}{TERMINATOR}", block.encode())),
    );
}

/// The block a row's marker names, if it carries one.
fn row_block(line: &Line) -> Option<FoldBlock> {
    line.iter().find_map(|span| {
        span.content
            .strip_prefix(PREFIX)?
            .strip_suffix(TERMINATOR)
            .and_then(FoldBlock::decode)
    })
}

/// The header rows among `rows`, each with the block it heads.
pub(crate) fn marks(rows: &[Line]) -> Vec<(usize, FoldBlock)> {
    rows.iter()
        .enumerate()
        .filter_map(|(index, row)| Some((index, row_block(row)?)))
        .collect()
}

/// Drop the marker from a row read as text.
pub(crate) fn strip(line: &mut Line) {
    line.retain(|span| !span.content.starts_with(PREFIX));
}

/// Drop the markers from rows leaving the view.
pub(crate) fn strip_rows(rows: &mut [Line]) {
    rows.iter_mut().for_each(strip);
}

/// A block's header row: ` ▸ Title · summary` collapsed, ` ▾ Title · summary` expanded (an
/// empty summary leaves the separator out). The glyph and summary are dim, the title in
/// `title_color`.
pub(crate) fn header(
    expanded: bool,
    title: &str,
    title_color: ThemeColor,
    summary: &str,
    theme: &Theme,
) -> Line {
    let dim = theme.fg_style(ThemeColor::Dim);
    let mut row = vec![
        Span::raw(" "),
        Span::styled(
            format!("{} ", if expanded { EXPANDED } else { COLLAPSED }),
            dim,
        ),
        Span::styled(title.to_string(), theme.fg_style(title_color)),
    ];
    if !summary.is_empty() {
        row.push(Span::styled(format!(" \u{b7} {summary}"), dim));
    }
    row
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A marked row gives back its block, strips to its visible spans, and the marker is
    /// zero-width.
    #[test]
    fn a_marked_header_row_names_its_block_and_strips_clean() {
        let rows: Vec<Line> = [
            FoldBlock::Thinking(3),
            FoldBlock::Diffs,
            FoldBlock::McpTexts,
        ]
        .into_iter()
        .map(|block| {
            let mut row = vec![Span::raw("head")];
            mark(&mut row, block);
            row
        })
        .chain([vec![Span::raw("body")]])
        .collect();
        let mut stripped = rows[0].clone();
        strip(&mut stripped);
        assert_eq!(
            (marks(&rows), stripped, crate::width::line_width(&rows[0])),
            (
                vec![
                    (0, FoldBlock::Thinking(3)),
                    (1, FoldBlock::Diffs),
                    (2, FoldBlock::McpTexts),
                ],
                vec![Span::raw("head")],
                4
            )
        );
    }
}
