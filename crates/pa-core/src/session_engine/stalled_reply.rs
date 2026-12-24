//! Stalled final replies: a run's last reply that ends the turn while the work it describes was
//! never done. The agent loop ends a turn on any reply without a tool call, and open models often
//! end one early in two ways the provider reports as a clean stop:
//!
//! - **An announced action.** The reply says what the model does next ("Let me run the tests
//!   now.", "Next I'll fix the parser:") and stops there, so the step it announced never runs.
//! - **A tool call written as text.** The reply carries a call in a model's own tool-call markup
//!   (`<tool_call>`, `[TOOL_CALLS]`, `{"name": "eval", ...}`) instead of the function-calling
//!   interface, so nothing runs.
//!
//! The retry driver (`super::auto_retry`) continues such a run behind a hidden guiding row that
//! says what went wrong, keeping the stalled reply in the context, at most
//! [`MAX_STALLED_REPLY_RECOVERIES`] times per prompt. Oh My Pi recovers the same stops (its
//! `turn-recovery.ts`), asking a judge model whether each text-only final reply promised work;
//! this detector is a text check instead, so a turn's end costs no model call. It is
//! deliberately narrow: a reply that reports, answers, offers options, asks the user something
//! or waits on a background job's done notice ends its turn as before, and a missed stall costs
//! no more than it did without the recovery.

use pa_agent::types::{AssistantContent, AssistantMessage, StopReason};

/// Stalled replies a prompt's run is continued behind a guiding row: one more stall after these
/// ends the turn on that reply, as a reply with no recovery would. Oh My Pi allows three per
/// kind; two keep a model that only narrates from spending a prompt's budget on nudges.
pub const MAX_STALLED_REPLY_RECOVERIES: u32 = 2;

/// Tool-call markup that is never part of an answer to a person: each model family's own
/// in-text call syntax (Hermes/Qwen and GLM `<tool_call>`, Llama/GLM `<function=`, Mistral
/// `[TOOL_CALLS]`, `DeepSeek`'s full-width call tokens, Kimi's call sections, Gemini's
/// `tool_code`, Anthropic-style `<invoke name=`) and the JSON a model writes when it describes
/// a call to the kernel tool instead of making it.
const TEXT_TOOL_CALL_MARKERS: &[&str] = &[
    "<tool_call>",
    "</tool_call>",
    "<function=",
    "[TOOL_CALLS]",
    "<｜tool▁call",
    "<|tool_call",
    "<|tool_calls_section_begin|>",
    "<tool_code>",
    "```tool_code",
    "call:default_api",
    "<invoke name=",
    "\"name\": \"eval\"",
    "\"name\":\"eval\"",
];

/// How a last line opens when it announces the model's own next step.
const ACTION_LEADS: &[&str] = &[
    "let me ",
    "let's ",
    "i'll ",
    "i will ",
    "i'm going to ",
    "i am going to ",
    "now i'll ",
    "now i will ",
    "now let me ",
    "now, let me ",
    "next i'll ",
    "next, i'll ",
    "next let me ",
    "next, let me ",
];

/// Words that make an announcement conditional, a hand-off or a wait rather than a step the
/// model owes now: "Let me know...", "I'll leave the rest to you", "I'll check once the build's
/// done notice arrives". Matched as whole words of the lowercased line.
const NOT_OWED_WORDS: &[&str] = &[
    "know", "if", "you", "wait", "waiting", "once", "when", "after", "notice", "want", "prefer",
];

/// Why a final reply stalled.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StalledReply {
    /// The reply ends by announcing a step it never took.
    AnnouncedAction,
    /// The reply carries a tool call written as text.
    TextToolCall,
}

impl StalledReply {
    /// Whether `message`, a run's final reply, stalled. Only a clean stop with visible text and
    /// no tool call can: a reply with a call runs it, a silent one is the incomplete-reply retry's
    /// (`super::provider_retry::incomplete_reply_reason`), and any other stop reason is the
    /// failure or abort it reports.
    #[must_use]
    pub fn of(message: &AssistantMessage) -> Option<Self> {
        if message.stop_reason != StopReason::Stop {
            return None;
        }
        let mut text = String::new();
        for block in &message.content {
            match block {
                AssistantContent::Text(part) => {
                    text.push_str(&part.text);
                    text.push('\n');
                }
                AssistantContent::ToolCall(_) => return None,
                AssistantContent::Thinking(_) => {}
            }
        }
        if TEXT_TOOL_CALL_MARKERS
            .iter()
            .any(|marker| text.contains(marker))
        {
            return Some(Self::TextToolCall);
        }
        let last_line = text.lines().map(str::trim).rfind(|line| !line.is_empty())?;
        announces_action(last_line).then_some(Self::AnnouncedAction)
    }

    /// The hidden guiding row the continued run reads after the stalled reply.
    #[must_use]
    pub fn guidance(self) -> &'static str {
        match self {
            Self::AnnouncedAction => {
                "[turn-recovery] Your reply said what you would do next and then ended the turn, so that step never ran. Take it now with an eval call. If the work is already finished, give the final answer instead; if you are waiting for a background job's done notice, say so in one line."
            }
            Self::TextToolCall => {
                "[turn-recovery] Your reply contained a tool call written as text, so nothing ran: text is never executed. Call the eval tool through the function-calling interface, with the Scheme code as its `code` argument. Do not repeat the text version."
            }
        }
    }

    /// The kind's wire name: the guiding row's `details.stall`.
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::AnnouncedAction => "announced_action",
            Self::TextToolCall => "text_tool_call",
        }
    }
}

/// Whether a reply's last non-empty `line` announces the model's own next step: its last sentence
/// opens with an action lead ([`ACTION_LEADS`]) and is no question, condition, hand-off or wait
/// ([`NOT_OWED_WORDS`]), or the line leads into something the reply never shows (a trailing
/// colon).
fn announces_action(line: &str) -> bool {
    let line = line
        .trim_start_matches(|c: char| matches!(c, '*' | '_' | '-' | '#' | '>') || c.is_whitespace())
        .trim_end_matches(|c: char| matches!(c, '*' | '_') || c.is_whitespace());
    if line.ends_with('?') {
        return false;
    }
    if line.ends_with(':') {
        return true;
    }
    // Models write the apostrophe either way: "I’ll" leads like "I'll".
    let lower = line.to_lowercase().replace('\u{2019}', "'");
    // The announcement is the line's last sentence: "Found it. Let me fix it now."
    let body = lower.trim_end_matches(['.', '!']);
    let sentence = [". ", "! "]
        .iter()
        .filter_map(|end| body.rfind(end))
        .max()
        .map_or(body, |at| body[at + 2..].trim_start());
    if !ACTION_LEADS.iter().any(|lead| sentence.starts_with(lead)) {
        return false;
    }
    !sentence
        .split(|c: char| !c.is_alphanumeric() && c != '\'')
        .any(|word| NOT_OWED_WORDS.contains(&word))
}

#[cfg(test)]
mod tests;
