//! Compaction without a summary call (`compaction.strategy: "stub"`): the turns a compaction
//! removes are replaced by a stub built from their own rows, with no model request, so the same
//! history always gives the same bytes and a compaction costs nothing to run.
//!
//! The stub keeps, oldest first: each removed user prompt's first line; each removed `eval`
//! call's plan note (its code's first `;` comment line, else the start of its first line) with
//! its tool call id; and each final reply's first line. It counts what was removed and says how
//! to read it back: the removed rows stay in the transcript, and `history-read` reads this
//! session's own rows, compacted ones included (`#:tool-call id` reads one call). The previous
//! compaction's text rides at its head, so nothing an earlier compaction kept is lost. The
//! whole stub is capped: past [`STUB_MAX_CHARS`] the oldest removed lines go first, and the
//! stub says how many.
//!
//! Adapted from Nodecode's eviction without summaries (`context.lisp`, `src/session/recall.lisp`,
//! MIT), which stands a stub with a recall pointer and each evicted cell's plan note in for the
//! turns it evicts.

use std::fmt::Write as _;

use pa_types::ai::{AssistantContentBlock, UserContent, UserContentBlock};
use pa_types::session::AgentMessage;

/// The most characters a stub takes, the previous compaction's text included.
pub(crate) const STUB_MAX_CHARS: usize = 12_000;

/// The most characters the previous compaction's text keeps at the stub's head.
const PREVIOUS_MAX_CHARS: usize = 6_000;

/// The most characters one prompt, plan note or reply line keeps.
const LINE_MAX_CHARS: usize = 200;

/// The stub that stands in for `removed` (the history a compaction removes, then a split turn's
/// prefix), after the previous compaction's text.
pub(crate) fn stub_summary(removed: &[AgentMessage], previous: Option<&str>) -> String {
    let mut lines = Vec::new();
    let (mut prompts, mut calls, mut replies) = (0usize, 0usize, 0usize);
    for message in removed {
        match message {
            AgentMessage::User(user) => {
                prompts += 1;
                lines.push(format!("- user: {}", first_line(&user_text(&user.content))));
            }
            AgentMessage::Assistant(assistant) => {
                let mut called = false;
                for block in &assistant.content {
                    match block {
                        AssistantContentBlock::ToolCall(call) => {
                            called = true;
                            calls += 1;
                            let code = call
                                .arguments
                                .get("code")
                                .or_else(|| call.arguments.get("command"))
                                .and_then(serde_json::Value::as_str)
                                .unwrap_or_default();
                            lines.push(format!(
                                "  - {} {}: {}",
                                call.name,
                                call.id,
                                plan_note(code)
                            ));
                        }
                        AssistantContentBlock::Text(_) | AssistantContentBlock::Thinking(_) => {}
                    }
                }
                let text = assistant.content.iter().find_map(|block| match block {
                    AssistantContentBlock::Text(text) if !text.text.trim().is_empty() => {
                        Some(text.text.as_str())
                    }
                    AssistantContentBlock::Text(_)
                    | AssistantContentBlock::Thinking(_)
                    | AssistantContentBlock::ToolCall(_) => None,
                });
                if let (false, Some(text)) = (called, text) {
                    replies += 1;
                    lines.push(format!("  - reply: {}", first_line(text)));
                }
            }
            AgentMessage::ToolResult(_)
            | AgentMessage::BashExecution(_)
            | AgentMessage::Custom(_)
            | AgentMessage::BranchSummary(_)
            | AgentMessage::CompactionSummary(_) => {}
        }
    }
    let count = |count: usize, one: &str, many: &str| match count {
        1 => format!("1 {one}"),
        count => format!("{count} {many}"),
    };
    let head = format!(
        "[compacted without a summary: {}, {} and {} were removed from the context. Their full rows stay in this session's transcript: read them with `(history-read #:start 0 #:limit 20)` (oldest first), or one call's code and result with `(history-read #:tool-call id)` using an id below.]",
        count(prompts, "user prompt", "user prompts"),
        count(calls, "tool call", "tool calls"),
        count(replies, "reply", "replies"),
    );
    let previous = previous.map(|previous| {
        let kept = cut(previous.trim(), PREVIOUS_MAX_CHARS);
        format!("\n\n## Before the previous compaction\n\n{kept}")
    });
    let fixed = head.chars().count() + previous.as_ref().map_or(0, |text| text.chars().count());
    // The newest lines are kept first: past the cap, the oldest go.
    let budget = STUB_MAX_CHARS.saturating_sub(fixed + 64);
    let mut kept = Vec::new();
    let mut used = 0usize;
    for line in lines.iter().rev() {
        let size = line.chars().count() + 1;
        if used + size > budget {
            break;
        }
        used += size;
        kept.push(line.as_str());
    }
    kept.reverse();
    let omitted = lines.len() - kept.len();
    let mut stub = head;
    if let Some(previous) = previous {
        stub.push_str(&previous);
    }
    stub.push_str("\n\n## Removed turns\n");
    if omitted > 0 {
        let _ = write!(stub, "\n({omitted} older lines omitted)");
    }
    for line in kept {
        stub.push('\n');
        stub.push_str(line);
    }
    stub
}

/// A user message's text, its text blocks joined.
fn user_text(content: &UserContent) -> String {
    match content {
        UserContent::Text(text) => text.clone(),
        UserContent::Blocks(blocks) => blocks
            .iter()
            .filter_map(|block| match block {
                UserContentBlock::Text(text) => Some(text.text.as_str()),
                UserContentBlock::Image(_) | UserContentBlock::Raw(_) => None,
            })
            .collect::<Vec<_>>()
            .join("\n"),
    }
}

/// A cell's plan note: its first `;` comment line without the semicolons, else the start of its
/// first line.
fn plan_note(code: &str) -> String {
    let lines = || code.lines().map(str::trim).filter(|line| !line.is_empty());
    match lines().find(|line| line.starts_with(';')) {
        Some(comment) => first_line(comment.trim_start_matches(';')),
        None => first_line(lines().next().unwrap_or("(empty)")),
    }
}

/// The first non-empty line of `text`, at most [`LINE_MAX_CHARS`] characters.
fn first_line(text: &str) -> String {
    let line = text
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .unwrap_or("(empty)");
    cut(line, LINE_MAX_CHARS)
}

/// `text` cut to `max` characters, with `…` where it was cut.
fn cut(text: &str, max: usize) -> String {
    if text.chars().count() <= max {
        return text.to_string();
    }
    let mut kept: String = text.chars().take(max.saturating_sub(1)).collect();
    kept.push('…');
    kept
}
