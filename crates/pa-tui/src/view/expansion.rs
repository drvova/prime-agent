//! Per-card expansion (the TS components' private `expanded`):
//! `toggled_cards` holds the indices whose card a click flipped away
//! from the conversation level (XOR), so new entries, rebuilds, and
//! the Ctrl+O reset need no code.

use super::AgentView;
use crate::chat::Detail;
use crate::fold::FoldBlock;

impl AgentView {
    /// The detail one entry's card renders at: the conversation level,
    /// flipped for the entries a click toggled away from it. Exact for
    /// both sides: the never-toggled entries get `self.detail` (a click
    /// can only toggle the kinds `transcript_click_target` matches),
    /// and the card renderers read this `Detail` only through
    /// `tool_output_expanded()`. The level's other readers never see the
    /// flip: thinking blocks belong to rows no click can toggle, and the
    /// ipython card's edit diffs read the conversation level (`self.detail`)
    /// passed beside this one.
    #[must_use]
    pub(super) fn entry_detail(&self, index: usize) -> Detail {
        if self.toggled_cards.contains(&index) {
            if self.detail.tool_output_expanded() {
                Detail::Overview
            } else {
                Detail::All
            }
        } else {
            self.detail
        }
    }

    /// Toggle the clicked card's own expansion; the invalidation rides the in-place-mutation
    /// path, so a paused window keeps its absolute row while the clicked card grows or shrinks.
    /// Only the card's own rows go stale: no other entry's spacing or rows read its expansion
    /// (`conversation_leading` reads the level and the neighbours' kinds), so the heights of
    /// the cards below stay cached.
    pub(crate) fn toggle_card_expansion(&mut self, index: usize) {
        self.prepare_entry_mutation(index);
        if !self.toggled_cards.remove(&index) {
            self.toggled_cards.insert(index);
        }
        self.mark_entry_rows_stale(index);
    }

    /// Whether a click flipped `block` of entry `index` away from the level.
    #[must_use]
    pub(super) fn block_flipped(&self, index: usize, block: FoldBlock) -> bool {
        self.toggled_blocks.contains(&(index, block))
    }

    /// The thinking blocks of entry `index` a click flipped away from the level, by position.
    #[must_use]
    pub(super) fn thinking_flips(&self, index: usize) -> Vec<u16> {
        self.toggled_blocks
            .range((index, FoldBlock::Thinking(0))..=(index, FoldBlock::McpTexts))
            .filter_map(|(_, block)| match block {
                FoldBlock::Thinking(ordinal) => Some(*ordinal),
                FoldBlock::Diffs | FoldBlock::McpTexts => None,
            })
            .collect()
    }

    /// The levels a cell card's own blocks follow: the conversation level, flipped for each
    /// block (the edit diffs, the MCP text results) whose header a click toggled. Both open
    /// where `edit_diffs_expanded`.
    #[must_use]
    pub(super) fn block_levels(&self, index: usize) -> crate::tool_card::BlockLevels {
        let level = |block| {
            if !self.block_flipped(index, block) {
                self.detail
            } else if self.detail.edit_diffs_expanded() {
                Detail::Overview
            } else {
                Detail::Details
            }
        };
        crate::tool_card::BlockLevels {
            diffs: level(FoldBlock::Diffs),
            mcp_texts: level(FoldBlock::McpTexts),
        }
    }

    /// Toggle one block of entry `index` (its header was clicked): the same in-place mutation
    /// as a card's toggle, so only that entry's rows go stale and a paused window keeps its row.
    pub(crate) fn toggle_block(&mut self, index: usize, block: FoldBlock) {
        self.prepare_entry_mutation(index);
        if !self.toggled_blocks.remove(&(index, block)) {
            self.toggled_blocks.insert((index, block));
        }
        self.mark_entry_rows_stale(index);
    }

    /// The Ctrl+O cycle (`app.tools.expand`, TS `toggleToolOutputExpansion` +
    /// `applyChatExpansion`): step the conversation level and reset every card and block to it
    /// — the flips are XOR-ed against the level. The stale-mark is required: a toggled entry's
    /// cache slot holds its flipped rows.
    pub(crate) fn cycle_detail(&mut self) {
        let blocks: Vec<usize> = std::mem::take(&mut self.toggled_blocks)
            .into_iter()
            .map(|(index, _)| index)
            .collect();
        for index in std::mem::take(&mut self.toggled_cards)
            .into_iter()
            .chain(blocks)
        {
            self.mark_entry_stale(index);
        }
        self.detail = self.detail.next();
    }
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;
    use crate::chat::{ChatEntry, ToolResultView};
    use crate::theme::{ColorMode, Theme};
    use crate::tool_card::ToolCallCard;
    use serde_json::json;

    /// A settled `bash` card whose output out-talls the collapsed preview, so expansion is the
    /// only way its first output lines render.
    pub(in crate::view) fn finished_tool_card(id: &str, line: &str) -> ChatEntry {
        let output = (1..=8)
            .map(|number| format!("{line} {number}"))
            .collect::<Vec<_>>()
            .join("\n");
        // A fixed run time: two `Instant::now()` reads can be equal (Windows'
        // clock), and a card whose run took no time shows none.
        let started = std::time::Instant::now();
        ChatEntry::Tool(Box::new(ToolCallCard {
            id: id.to_string(),
            name: "bash".to_string(),
            args: json!({ "command": "echo hi" }),
            started: true,
            started_at: Some(started),
            ended_at: Some(started + std::time::Duration::from_millis(1)),
            result: Some(ToolResultView {
                content: vec![json!({ "type": "text", "text": output })],
                details: serde_json::Value::Null,
                is_error: false,
            }),
            result_partial: false,
            aborted: false,
        }))
    }

    pub(in crate::view) fn transcript_text(view: &mut AgentView) -> String {
        view.render_transcript(80)
            .iter()
            .map(|line| line.iter().map(|span| span.content.as_str()).collect())
            .collect::<Vec<String>>()
            .join("\n")
    }

    /// A toggle re-measures the toggled card alone: the cards below keep their cached heights,
    /// so opening one card in a long run never re-measures the rest.
    #[test]
    fn a_toggle_remeasures_only_the_toggled_card() {
        let mut view = AgentView::new(Theme::builtin("prime", ColorMode::TrueColor));
        for id in ["c0", "c1", "c2", "c3"] {
            view.push_entry(finished_tool_card(id, "line"));
        }
        let before = view.layout_pass(80).total;
        view.toggle_card_expansion(0);
        crate::view::layout::ENTRY_VISITS.with(|count| count.set(0));
        let after = view.layout_pass(80).total;
        assert_eq!(
            (
                after > before,
                crate::view::layout::ENTRY_VISITS.with(std::cell::Cell::get)
            ),
            (true, 1)
        );
    }

    /// The Ctrl+O cycle resets a toggled card (TS `applyChatExpansion` overwrites every
    /// component's `expanded`): the cleared flip re-renders.
    #[test]
    fn the_detail_cycle_resets_a_toggled_card() {
        let mut view = AgentView::new(Theme::builtin("prime", ColorMode::TrueColor));
        view.push_entry(finished_tool_card("c0", "alpha"));
        view.push_entry(finished_tool_card("c1", "beta"));
        assert_eq!(view.detail, Detail::Overview);
        // The click toggles card 0 alone: its windowed middle lines render,
        // card 1's stay folded.
        view.toggle_card_expansion(0);
        let toggled = transcript_text(&mut view);
        assert!(
            toggled.contains("alpha 4"),
            "the clicked card's own output expanded: {toggled}"
        );
        assert!(
            !toggled.contains("beta 4"),
            "the other card stays collapsed: {toggled}"
        );
        // The cycle resets every card to each new level: `details` keeps
        // the output collapsed, `all` expands every card.
        view.cycle_detail();
        let at_details = transcript_text(&mut view);
        assert_eq!(view.detail, Detail::Details);
        assert!(
            !at_details.contains("alpha 4"),
            "the cycle reset the toggled card: {at_details}"
        );
        view.cycle_detail();
        let at_all = transcript_text(&mut view);
        assert!(
            at_all.contains("alpha 4") && at_all.contains("beta 4"),
            "the `all` level expands every card: {at_all}"
        );
        view.cycle_detail();
        let collapsed = transcript_text(&mut view);
        assert_eq!(view.detail, Detail::Overview);
        assert!(
            !collapsed.contains("alpha 4"),
            "no stale flipped rows survive the cycle: {collapsed}"
        );
    }
}
