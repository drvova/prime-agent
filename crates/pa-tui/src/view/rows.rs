//! The per-entry transcript row builders: the spacing classification
//! (TS `getSpacingContent`), the leading-space scan (TS
//! `shouldAddLeadingSpace`), and `render_entry` — the one producer of
//! a chat entry's cached layout rows.

use super::AgentView;
use crate::chat::{
    render_assistant_with_style, render_text_rows, render_user_block_with_style, ChatEntry,
};
use crate::theme::ThemeColor;
use crate::Line;

use super::layout;

/// TS `getSpacingContent`: an assistant message's conversation-spacing
/// classification at the current detail level.
enum SpacingContent {
    Visible,
    ToolOnly,
    Hidden,
}

impl AgentView {
    /// TS `createConversationSpacing.shouldAddLeadingSpace` for one spacing-driven custom row:
    /// scan back over entries that contribute no rows at this detail level, then apply the rules.
    pub(super) fn conversation_leading(&self, index: usize, expanded: bool) -> bool {
        let mut idx = index;
        let mut tool_separator = false;
        while idx > 0 {
            idx -= 1;
            match &self.chat[idx] {
                ChatEntry::Assistant(message) => {
                    match self.assistant_spacing_content(message) {
                        SpacingContent::Hidden => {}
                        SpacingContent::ToolOnly => {
                            tool_separator = true;
                        }
                        SpacingContent::Visible => {
                            // TS `hasTrailingSpace` on the visible body (`precededByToolActivity`
                            // is the full compact set).
                            let preceded_by_tool =
                                idx > 0 && Self::is_compact_neighbor(&self.chat[idx - 1]);
                            if tool_separator || message.has_trailing_space(preceded_by_tool) {
                                return false;
                            }
                            // An assistant message is never a compact neighbor; both rules add
                            // the leading blank here.
                            return true;
                        }
                    }
                }
                preceding => {
                    if tool_separator && !Self::is_compact_neighbor(preceding) {
                        return false;
                    }
                    if expanded {
                        return true;
                    }
                    return !Self::is_compact_neighbor(preceding);
                }
            }
        }
        // The scan exhausted the transcript: TS keeps the tool separator with a trailing space;
        // with nothing preceding, the expanded form sits flush.
        if tool_separator {
            return false;
        }
        !expanded
    }

    fn assistant_spacing_content(&self, message: &crate::chat::AssistantMessage) -> SpacingContent {
        let visible_body = message.blocks.iter().any(|block| match block {
            crate::chat::MessageBlock::Thinking(text) => {
                self.detail.show_thinking() && !text.trim().is_empty()
            }
            crate::chat::MessageBlock::Text(text) => !text.trim().is_empty(),
        });
        if visible_body || message.aborted || (message.error.is_some() && !message.has_tool_calls) {
            return SpacingContent::Visible;
        }
        if message.has_tool_calls {
            SpacingContent::ToolOnly
        } else {
            SpacingContent::Hidden
        }
    }

    /// The streaming assistant entry's rows through the one-slot cache (`None` for every other
    /// entry): a hit replays the last rows, a miss renders once and fills the slot, so the row
    /// count and the paint of one revision share a single render.
    pub(super) fn streaming_entry_rows(
        &self,
        index: usize,
        width: usize,
        spacing: bool,
        preceded_by_tool: bool,
    ) -> Option<std::sync::Arc<Vec<Line>>> {
        let ChatEntry::Assistant(message) = &self.chat[index] else {
            return None;
        };
        if !message.streaming {
            return None;
        }
        let detail = self.entry_detail(index);
        let thinking_flips = self.thinking_flips(index);
        if let Some(slot) = self.streaming_rows.borrow().as_ref() {
            if slot.index == index
                && slot.width == width
                && slot.detail == detail
                && slot.thinking_flips == thinking_flips
                && slot.spacing == spacing
                && slot.preceded_by_tool == preceded_by_tool
                && slot.message == **message
            {
                return Some(slot.rows.clone());
            }
        }
        let rows = std::sync::Arc::new(self.render_entry(
            index,
            &self.chat[index],
            width,
            index == 0,
            preceded_by_tool,
        ));
        *self.streaming_rows.borrow_mut() = Some(layout::StreamingEntryRows {
            index,
            width,
            detail,
            thinking_flips,
            spacing,
            preceded_by_tool,
            message: (**message).clone(),
            rows: rows.clone(),
        });
        Some(rows)
    }

    /// Lay out one chat entry's transcript rows (the only producer of
    /// cached layout rows).
    pub(super) fn render_entry(
        &self,
        index: usize,
        entry: &ChatEntry,
        width: usize,
        first: bool,
        preceded_by_tool_activity: bool,
    ) -> Vec<Line> {
        #[cfg(test)]
        layout::ENTRY_RENDERS.with(|count| count.set(count.get() + 1));
        let detail = self.entry_detail(index);
        match entry {
            ChatEntry::Status { text, kind } => {
                let style = match kind {
                    crate::chat::StatusKind::Info => self.theme.fg_style(ThemeColor::Dim),
                    crate::chat::StatusKind::Warning => self.theme.fg_style(ThemeColor::Warning),
                    crate::chat::StatusKind::Error => self.theme.fg_style(ThemeColor::Error),
                };
                let mut rows = Vec::new();
                rows.push(Vec::new());
                rows.extend(render_text_rows(text, style, width));
                rows
            }
            ChatEntry::RunSummary(row) => {
                let mut rows = vec![Vec::new()];
                rows.extend(render_text_rows(
                    &row.text_at(width),
                    self.theme.fg_style(ThemeColor::Dim),
                    width,
                ));
                rows
            }
            ChatEntry::User {
                text,
                sent_at,
                images,
            } => {
                let mut md = crate::markdown::MarkdownStyle::from_theme(&self.theme);
                md.code_block_indent.clone_from(&self.code_block_indent);
                md.link_base_url = url::Url::from_directory_path(&self.chrome.cwd).ok();
                let mut rows = Vec::new();
                // TS `addMessageToChat`: a user submission leads with `Spacer(1)` EXCEPT the
                // skill invocation's argument text, which joins the card below.
                let follows_skill_card =
                    index > 0 && matches!(self.chat[index - 1], ChatEntry::SkillInvocation(_));
                if !first && !follows_skill_card {
                    rows.push(Vec::new());
                }
                let start = rows.len();
                rows.extend(render_user_block_with_style(text, &self.theme, &md, width));
                if self.show_images {
                    // The pasted images render inside the slab, above its closing blank row.
                    let closing = rows.len().saturating_sub(1).max(start);
                    rows.splice(
                        closing..closing,
                        crate::chat::render_user_images(images, &self.theme, width),
                    );
                }
                // The send time, flush right on the first text row when it fits beside the
                // text; it never adds a row, so the entry's height is unchanged.
                let clock = sent_at.and_then(pa_types::platform::local_clock);
                if let (Some((hour, minute)), Some(row)) = (clock, rows.get_mut(start + 1)) {
                    let clock = format!("{hour:02}:{minute:02}  ");
                    let content: String = row.iter().map(|span| span.content.as_str()).collect();
                    let used = crate::width::str_width(content.trim_end());
                    if used + 2 + clock.len() <= width {
                        let bg = self.theme.bg_style(crate::theme::ThemeBg::UserMessageBg);
                        let dim = bg.patch(self.theme.fg_style(crate::theme::ThemeColor::Dim));
                        *row = crate::width::truncate_line(row, width - clock.len(), "");
                        row.push(crate::Span::styled(clock, dim));
                    }
                }
                rows
            }
            ChatEntry::SlashCommand { text } => {
                // The echo row leads with a spacer when the chat is not
                // empty (TS `Spacer(1)`).
                let mut rows = Vec::new();
                if !first {
                    rows.push(Vec::new());
                }
                rows.extend(crate::chat_slash::render_slash_command(
                    text,
                    &self.theme,
                    width,
                ));
                rows
            }
            ChatEntry::CompactionSummary {
                summary,
                tokens_before,
                custom_instructions,
            } => {
                // TS `addMessageToChat`: the summary follows the previous
                // component with `Spacer(1)` when not first.
                let mut rows = Vec::new();
                if !first {
                    rows.push(Vec::new());
                }
                rows.extend(crate::compaction_row::render_compaction_summary(
                    summary,
                    *tokens_before,
                    custom_instructions.as_deref(),
                    // TS `applyChatExpansion` fans `toolOutputExpanded` out to every
                    // `ExpandableEventMessage`; the summary stays collapsed until the cycle
                    // reaches `all`.
                    detail.tool_output_expanded(),
                    &self.theme,
                    width,
                ));
                rows
            }
            ChatEntry::Assistant(message) => {
                let mut md = crate::markdown::MarkdownStyle::from_theme(&self.theme)
                    .for_replies(&self.theme);
                md.code_block_indent.clone_from(&self.code_block_indent);
                md.link_base_url = url::Url::from_directory_path(&self.chrome.cwd).ok();
                // The per-entry block cache (TS's per-component `blockCache`): a streaming
                // message's settled blocks replay per frame; a settled message drops the copy.
                if message.streaming {
                    let mut caches = self.md_caches.borrow_mut();
                    let cache = caches
                        .entry(index)
                        .or_insert_with(crate::markdown::MarkdownBlockCache::streaming);
                    render_assistant_with_style(
                        message,
                        detail,
                        &self.thinking_flips(index),
                        &self.theme,
                        &md,
                        width,
                        preceded_by_tool_activity,
                        cache,
                    )
                } else {
                    self.md_caches.borrow_mut().remove(&index);
                    let mut settled = crate::markdown::MarkdownBlockCache::default();
                    render_assistant_with_style(
                        message,
                        detail,
                        &self.thinking_flips(index),
                        &self.theme,
                        &md,
                        width,
                        preceded_by_tool_activity,
                        &mut settled,
                    )
                }
            }
            ChatEntry::Tool(card) => {
                // TS `ToolExecutionComponent`: the leading spacer rides on `shouldAddLeadingSpace`
                // (consecutive cards stay flush).
                let mut rows: Vec<Line> = Vec::new();
                if self.conversation_leading(index, detail.tool_output_expanded()) {
                    rows.push(Vec::new());
                }
                rows.extend(crate::tool_card::render_tool_card(
                    card,
                    self.pulse_frame,
                    detail,
                    self.detail,
                    self.block_levels(index),
                    &self.theme,
                    width,
                    self.show_images,
                ));
                rows
            }
            ChatEntry::BashExecution(card) => {
                // TS `BashExecutionComponent` mounts with `Spacer(1)` unless it follows an
                // agent-message component (`suppressLeadingSpace`).
                let mut rows: Vec<Line> = Vec::new();
                if !card.suppress_leading_space {
                    rows.push(Vec::new());
                }
                // TS `keyText("tui.select.cancel")`: every key of the
                // binding joins the hint ("Esc/Ctrl+C").
                let cancel_hint = self.editor.keybindings().key_text("tui.select.cancel");
                rows.extend(crate::bash_card::render_bash_execution(
                    card,
                    self.pulse_frame,
                    detail.tool_output_expanded(),
                    &cancel_hint,
                    &self.theme,
                    width,
                ));
                rows
            }
            ChatEntry::AgentMessage(row) => crate::custom_message::render::render_agent_message(
                row,
                detail,
                &self.theme,
                width,
                self.conversation_leading(index, detail.tool_output_expanded()),
            ),
            // TS `addMessageToChat`'s user case: `Spacer(1)` when the chat is non-empty, then the
            // card.
            ChatEntry::SkillInvocation(row) => {
                crate::custom_message::skill_invocation::render_skill_invocation(
                    row,
                    detail,
                    &self.theme,
                    width,
                    !first,
                )
            }
            ChatEntry::InjectedPrompt(row) => {
                crate::custom_message::injected_prompt::render_injected_prompt(
                    row,
                    detail,
                    &self.theme,
                    width,
                )
            }
            ChatEntry::BackgroundCompletion(row) => {
                crate::custom_message::render::render_background_completion(
                    row,
                    detail,
                    &self.theme,
                    width,
                    self.conversation_leading(index, detail.tool_output_expanded()),
                )
            }
            ChatEntry::RefinementOutcome(row) => {
                crate::custom_message::refinement::render_refinement_outcome(
                    row,
                    detail,
                    &self.theme,
                    width,
                )
            }
            ChatEntry::CustomPanel(row) => {
                crate::custom_message::render::render_custom_panel(row, &self.theme, width)
            }
        }
    }
}
