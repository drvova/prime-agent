//! Context compaction: pure decision logic — token estimation, cut
//! points, summarization prompts. The LLM summarizer call and file-op
//! details land with the provider integration slice.

use pa_types::session::{AgentMessage, FileEntry};
use std::fmt::Write as _;

#[cfg(test)]
#[path = "compaction_threshold_tests.rs"]
mod threshold_tests;

pub const DEFAULT_RESERVE_TOKENS: u64 = 16_384;
pub const DEFAULT_KEEP_RECENT_TOKENS: u64 = 20_000;

/// The percentage of the context window past which a threshold compaction
/// always fires (guards estimate drift on large windows).
pub const COMPACT_THRESHOLD_RATIO: f64 = 0.95;
pub const DEFAULT_THRESHOLD_PERCENT: f64 = COMPACT_THRESHOLD_RATIO * 100.0;
/// The share of the compaction point past which the summary starts in the
/// background when `compaction.backgroundPercent` is unset.
pub const DEFAULT_BACKGROUND_PERCENT: f64 = 85.0;

/// The smallest headroom kept under the combined input+output ceiling (the
/// chars/4 estimate error); `reserve_tokens` raises it when larger.
pub const COMBINED_LIMIT_HEADROOM_FLOOR: u64 = 4_096;

/// The window a request sized from the model's window is sized against when
/// the model states none (a `models.json` model without `contextWindow`, a
/// catalog entry without specs: a window of 0). It only trims what a one-off
/// request carries (a branch summary, a refinement, what a compaction keeps);
/// an unknown window never triggers a compaction, which the provider's own
/// overflow error then owns.
const UNKNOWN_WINDOW_SIZING_TOKENS: u64 = 128_000;

/// The window to size a request against: `context_window`, or
/// [`UNKNOWN_WINDOW_SIZING_TOKENS`] when it is unknown (0).
#[must_use]
pub(crate) fn sizing_window(context_window: u64) -> u64 {
    if context_window == 0 {
        UNKNOWN_WINDOW_SIZING_TOKENS
    } else {
        context_window
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CompactionSettings {
    pub enabled: bool,
    /// Requested percentage ceiling; output and reserve headroom can trigger earlier.
    pub threshold_percent: f64,
    /// Headroom under the combined input+output ceiling (a floor of
    /// [`COMBINED_LIMIT_HEADROOM_FLOOR`]): combined-limit providers reject
    /// `input + requested output > contextWindow`.
    pub reserve_tokens: u64,
    pub keep_recent_tokens: u64,
    /// What replaces the compacted turns (`compaction.strategy`).
    pub strategy: CompactionStrategy,
    /// `compaction.backgroundPercent`: the percentage of the effective threshold past which
    /// the summary starts in the background ([`background_compaction_due`]); `None` is off.
    /// The settings resolve an unset value to [`DEFAULT_BACKGROUND_PERCENT`].
    pub background_percent: Option<f64>,
    /// `compaction.native`: whether a summary uses the provider's own compaction where the
    /// session model's provider serves one (`compact_session::native`); the session's own
    /// summary stays the fallback.
    pub native: bool,
}

/// What stands in for the turns a compaction removes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum CompactionStrategy {
    /// A model-written summary.
    #[default]
    Summary,
    /// A stub built from the removed rows, with no model call
    /// (`super::compaction_stub`); a `/compact` that names instructions still summarizes.
    Stub,
}

impl CompactionStrategy {
    /// The telemetry name of the strategy.
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            CompactionStrategy::Summary => "summary",
            CompactionStrategy::Stub => "stub",
        }
    }
}

impl Default for CompactionSettings {
    fn default() -> Self {
        Self {
            enabled: true,
            threshold_percent: DEFAULT_THRESHOLD_PERCENT,
            reserve_tokens: DEFAULT_RESERVE_TOKENS,
            keep_recent_tokens: DEFAULT_KEEP_RECENT_TOKENS,
            strategy: CompactionStrategy::Summary,
            background_percent: None,
            native: true,
        }
    }
}

/// Context tokens from usage: `totalTokens` when present, else the sum.
/// Output counts: the response becomes part of the next prompt.
#[must_use]
pub fn calculate_context_tokens(usage: &pa_types::ai::Usage) -> u64 {
    if usage.total_tokens > 0 {
        usage.total_tokens
    } else {
        usage.input + usage.output + usage.cache_read + usage.cache_write
    }
}

fn assistant_usage(message: &AgentMessage) -> Option<pa_types::ai::Usage> {
    let AgentMessage::Assistant(assistant) = message else {
        return None;
    };
    match assistant.stop_reason {
        pa_types::ai::StopReason::Aborted | pa_types::ai::StopReason::Error => None,
        _ => Some(assistant.usage),
    }
}

/// Last non-aborted assistant usage from session entries.
#[must_use]
pub fn get_last_assistant_usage(entries: &[FileEntry]) -> Option<pa_types::ai::Usage> {
    for entry in entries.iter().rev() {
        if let FileEntry::Message { message, .. } = entry {
            if let Some(usage) = assistant_usage(message) {
                return Some(usage);
            }
        }
    }
    None
}

/// How a context estimate sizes its images.
#[derive(Debug, Clone, Copy)]
pub enum ImageCosting<'a> {
    /// About 1,200 tokens each: no model is known.
    Flat,
    /// As a request to `model` sends them: the images its image budget keeps (at most
    /// `max_in_context`, the `images.maxInContext` setting) by the provider's formula over their
    /// pixel size, and each one it evicts as its placeholder.
    Request {
        model: &'a pa_types::ai::Model,
        max_in_context: Option<u64>,
    },
}

/// Chars/4 heuristic token estimate (conservative; overestimates), each image at a flat size.
#[must_use]
pub fn estimate_tokens(message: &AgentMessage) -> u64 {
    let mut images = super::image_budget::ContextImages::new(ImageCosting::Flat, &[]);
    estimate_tokens_with(message, &mut images)
}

/// [`estimate_tokens`] with each image sized by `images`.
fn estimate_tokens_with(
    message: &AgentMessage,
    images: &mut super::image_budget::ContextImages<'_>,
) -> u64 {
    let chars = |text: &str| text.chars().count() as u64;
    let mut blocks_tokens = |blocks: &[pa_types::ai::UserContentBlock]| {
        let mut text = 0u64;
        let mut image = 0u64;
        for block in blocks {
            match block {
                pa_types::ai::UserContentBlock::Text(content) => text += chars(&content.text),
                pa_types::ai::UserContentBlock::Image(content) => image += images.tokens(content),
                // Un-modeled blocks have no modeled size; TS sizes only typed blocks, so
                // estimate zero.
                pa_types::ai::UserContentBlock::Raw(_) => {}
            }
        }
        div4(text) + image
    };
    match message {
        AgentMessage::User(user) => match &user.content {
            pa_types::ai::UserContent::Text(text) => div4(chars(text)),
            pa_types::ai::UserContent::Blocks(blocks) => blocks_tokens(blocks),
        },
        AgentMessage::Assistant(assistant) => {
            let mut total = 0u64;
            for block in &assistant.content {
                match block {
                    pa_types::ai::AssistantContentBlock::Text(text) => total += chars(&text.text),
                    pa_types::ai::AssistantContentBlock::Thinking(thinking) => {
                        total += chars(&thinking.thinking);
                    }
                    pa_types::ai::AssistantContentBlock::ToolCall(call) => {
                        total += chars(&call.name)
                            + serde_json::to_string(&call.arguments)
                                .map_or(0, |json| json.chars().count() as u64);
                    }
                }
            }
            div4(total)
        }
        AgentMessage::Custom(custom) => match &custom.content {
            pa_types::ai::UserContent::Text(text) => div4(chars(text)),
            pa_types::ai::UserContent::Blocks(blocks) => blocks_tokens(blocks),
        },
        AgentMessage::ToolResult(result) => blocks_tokens(&result.content),
        AgentMessage::BashExecution(bash) => div4(chars(&bash.command) + chars(&bash.output)),
        AgentMessage::BranchSummary(summary) => div4(chars(&summary.summary)),
        AgentMessage::CompactionSummary(summary) => div4(chars(&summary.summary)),
    }
    .saturating_add(0) // keep type u64
}

fn div4(chars: u64) -> u64 {
    chars.div_ceil(4)
}

/// The effective compaction threshold: a retention-floored percentage capped by model safety.
/// PERCENTAGE: `context_window * threshold_percent / 100` (estimate drift on
/// large windows). COMBINED-LIMIT: `context_window - max_output_tokens -
/// max(reserve_tokens, COMBINED_LIMIT_HEADROOM_FLOOR)`: the output budget
/// must still fit. TS checks only `contextWindow - reserveTokens`; reserving
/// the output budget is a deliberate Rust-side fix. A non-positive threshold
/// disables the trigger.
#[must_use]
pub fn compaction_threshold(
    context_window: u64,
    max_output_tokens: u64,
    settings: &CompactionSettings,
) -> u64 {
    let percent = if pa_types::compaction::is_valid_threshold_percent(settings.threshold_percent) {
        settings.threshold_percent
    } else {
        DEFAULT_THRESHOLD_PERCENT
    };
    let requested = (context_window as f64 * (percent / 100.0)) as u64;
    // Retained history and both summary passes must fit below the trigger,
    // otherwise a low percentage re-summarizes the same retained context on
    // every tool turn. Two reserves cover both summary completion budgets;
    // the user messages a compaction carries and the files it reads again
    // ride above them.
    let retention_floor = settings
        .keep_recent_tokens
        .saturating_add(settings.reserve_tokens.saturating_mul(2))
        .saturating_add(super::compaction_carry::carried_user_budget_tokens(
            context_window,
        ))
        .saturating_add(super::compaction_files::recent_files_budget_tokens(
            context_window,
        ))
        .saturating_add(1);
    let percentage = requested.max(retention_floor);
    let headroom = settings.reserve_tokens.max(COMBINED_LIMIT_HEADROOM_FLOOR);
    let combined = context_window
        .saturating_sub(max_output_tokens)
        .saturating_sub(headroom);
    percentage.min(combined)
}

#[must_use]
pub fn should_compact(
    context_tokens: u64,
    context_window: u64,
    max_output_tokens: u64,
    settings: &CompactionSettings,
) -> bool {
    if !settings.enabled {
        return false;
    }
    if context_window == 0 {
        return false;
    }
    let threshold = compaction_threshold(context_window, max_output_tokens, settings);
    threshold > 0 && context_tokens > threshold
}

/// The effective requested output budget of the session's next model call:
/// the per-request default output budget (an explicitly configured
/// `maxTokens` unchanged; a catalog value `min(model.maxTokens, 32000)`),
/// plus the thinking budget budget-folding providers (Anthropic/Bedrock
/// models without adaptive thinking) add on top of it for the session's
/// reasoning level, capped at the model's declared max output; 0 when the
/// model declares no max output. The combined input+output ceiling reserves
/// what the request will actually claim, or a budget-folded request can
/// overflow while the trigger still says "not due".
#[must_use]
pub fn request_output_budget(
    model: &pa_types::ai::Model,
    thinking: pa_types::ai::ModelThinkingLevel,
) -> u64 {
    pa_ai::effective_request_max_tokens(model, thinking)
}

/// The message-anchored context estimate: the last valid assistant usage
/// anchors it, and messages after it add chars/4 estimates.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ContextTokensEstimate {
    pub tokens: u64,
    /// The live-message index the estimate anchored on; `None` when the
    /// context carries no valid assistant usage.
    pub last_usage_index: Option<usize>,
}

/// Estimate the context tokens: the last valid assistant usage plus
/// chars/4 estimates for the messages that trail it, their images sized by
/// `images`.
///
/// # Panics
///
/// The `expect` cannot fire: the index comes from an `rposition` over
/// messages with usage present.
#[must_use]
pub fn estimate_context_tokens(
    messages: &[AgentMessage],
    images: ImageCosting<'_>,
) -> ContextTokensEstimate {
    let mut images = super::image_budget::ContextImages::new(images, messages);
    match messages
        .iter()
        .rposition(|message| assistant_usage(message).is_some())
    {
        Some(index) => {
            let usage = assistant_usage(&messages[index]).expect("index from rposition");
            images.skip(&messages[..=index]);
            let trailing: u64 = messages[index + 1..]
                .iter()
                .map(|message| estimate_tokens_with(message, &mut images))
                .sum();
            ContextTokensEstimate {
                tokens: calculate_context_tokens(&usage) + trailing,
                last_usage_index: Some(index),
            }
        }
        None => ContextTokensEstimate {
            tokens: messages
                .iter()
                .map(|message| estimate_tokens_with(message, &mut images))
                .sum(),
            last_usage_index: None,
        },
    }
}

/// A message's timestamp (millis since the epoch; every role carries one).
fn message_timestamp(message: &AgentMessage) -> u64 {
    match message {
        AgentMessage::User(user) => user.timestamp,
        AgentMessage::Assistant(assistant) => assistant.timestamp,
        AgentMessage::Custom(custom) => custom.timestamp,
        AgentMessage::ToolResult(result) => result.timestamp,
        AgentMessage::BashExecution(bash) => bash.timestamp,
        AgentMessage::BranchSummary(summary) => summary.timestamp,
        AgentMessage::CompactionSummary(summary) => summary.timestamp,
    }
}

/// Whether the live context crossed the effective threshold
/// ([`compaction_threshold`]) and an automatic compaction should run. Usage
/// from before the newest `CompactionSummary` never re-triggers. The
/// images the estimate counts are sized by `images`.
#[must_use]
pub fn threshold_compaction_due(
    messages: &[AgentMessage],
    context_window: u64,
    max_output_tokens: u64,
    settings: &CompactionSettings,
    images: ImageCosting<'_>,
) -> bool {
    if !settings.enabled || context_window == 0 {
        return false;
    }
    live_context_tokens(messages, images).is_some_and(|context_tokens| {
        should_compact(context_tokens, context_window, max_output_tokens, settings)
    })
}

/// The soft threshold past which a summary starts in the background: the
/// `compaction.backgroundPercent` share of the effective threshold
/// ([`compaction_threshold`]). `None` when automatic compaction is off, the
/// window is unknown, the setting is unset, or the stub strategy makes no
/// model call worth starting early.
#[must_use]
pub fn background_threshold(
    context_window: u64,
    max_output_tokens: u64,
    settings: &CompactionSettings,
) -> Option<u64> {
    let percent = settings.background_percent?;
    let summarizes = match settings.strategy {
        CompactionStrategy::Summary => true,
        CompactionStrategy::Stub => false,
    };
    if !settings.enabled || context_window == 0 || !summarizes {
        return None;
    }
    let threshold = compaction_threshold(context_window, max_output_tokens, settings);
    Some((threshold as f64 * (percent / 100.0)) as u64)
}

/// Whether the live context sits past the soft threshold
/// ([`background_threshold`]) but not yet past the effective one: a summary
/// can start in the background, and the compaction that comes due adopts it.
/// The images the estimate counts are sized by `images`.
#[must_use]
pub fn background_compaction_due(
    messages: &[AgentMessage],
    context_window: u64,
    max_output_tokens: u64,
    settings: &CompactionSettings,
    images: ImageCosting<'_>,
) -> bool {
    let Some(soft) = background_threshold(context_window, max_output_tokens, settings) else {
        return false;
    };
    live_context_tokens(messages, images).is_some_and(|context_tokens| {
        context_tokens > soft
            && !should_compact(context_tokens, context_window, max_output_tokens, settings)
    })
}

/// The live context's tokens for the automatic triggers: `None` when nothing
/// measured it since the newest `CompactionSummary` (usage from before a
/// compaction never re-triggers) or the last turn failed. Images are sized
/// by `images`.
fn live_context_tokens(messages: &[AgentMessage], images: ImageCosting<'_>) -> Option<u64> {
    let compaction_timestamp = messages.iter().rev().find_map(|message| match message {
        AgentMessage::CompactionSummary(summary) => Some(summary.timestamp),
        _ => None,
    });
    let estimate = estimate_context_tokens(messages, images);
    let context_tokens = if let Some(index) = estimate.last_usage_index {
        // The usage anchor must postdate the latest compaction.
        if compaction_timestamp
            .is_some_and(|timestamp| message_timestamp(&messages[index]) <= timestamp)
        {
            return None;
        }
        estimate.tokens
    }
    // No valid usage: the last assistant's raw usage decides; error
    // turns never trigger.
    else {
        let Some(AgentMessage::Assistant(assistant)) = messages
            .iter()
            .rev()
            .find(|message| matches!(message, AgentMessage::Assistant(_)))
        else {
            return None;
        };
        if assistant.stop_reason == pa_types::ai::StopReason::Error {
            return None;
        }
        if compaction_timestamp.is_some_and(|timestamp| assistant.timestamp <= timestamp) {
            return None;
        }
        calculate_context_tokens(&assistant.usage)
    };
    Some(context_tokens)
}

/// Valid cut point indices: user/assistant/custom/branch/compaction-summary
/// messages plus `branch_summary` and `custom_message` entries. Never tool results.
#[must_use]
pub fn find_valid_cut_points(
    entries: &[FileEntry],
    start_index: usize,
    end_index: usize,
) -> Vec<usize> {
    let mut cut_points = Vec::new();
    for (i, entry) in entries
        .iter()
        .enumerate()
        .take(end_index.min(entries.len()))
        .skip(start_index)
    {
        match entry {
            FileEntry::Message { message, .. } => match message {
                AgentMessage::User(_)
                | AgentMessage::Assistant(_)
                | AgentMessage::Custom(_)
                | AgentMessage::BashExecution(_)
                | AgentMessage::BranchSummary(_)
                | AgentMessage::CompactionSummary(_) => cut_points.push(i),
                AgentMessage::ToolResult(_) => {}
            },
            FileEntry::BranchSummary { .. } | FileEntry::CustomMessage { .. } => {
                cut_points.push(i);
            }
            _ => {}
        }
    }
    cut_points
}

/// The user/bashExecution message (or branch boundary) starting the turn
/// containing `entry_index`; None when no turn start exists before it.
fn find_turn_start_index(
    entries: &[FileEntry],
    entry_index: usize,
    start_index: usize,
) -> Option<usize> {
    for i in (start_index..=entry_index).rev() {
        let entry = &entries[i];
        match entry {
            FileEntry::BranchSummary { .. }
            | FileEntry::CustomMessage { .. }
            | FileEntry::Message {
                message: AgentMessage::User(_) | AgentMessage::BashExecution(_),
                ..
            } => return Some(i),
            _ => {}
        }
    }
    None
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CutPointResult {
    pub first_kept_entry_index: usize,
    /// Turn start when splitting mid-turn (None otherwise).
    pub turn_start_index: Option<usize>,
    pub is_split_turn: bool,
}

/// Find the cut point keeping approximately `keep_recent_tokens`.
///
/// # Panics
///
/// The `unwrap` on the last cut point cannot fire: the cut-point list was
/// checked non-empty above.
#[must_use]
pub fn find_cut_point(
    entries: &[FileEntry],
    start_index: usize,
    end_index: usize,
    keep_recent_tokens: u64,
) -> CutPointResult {
    let cut_points = find_valid_cut_points(entries, start_index, end_index);
    if cut_points.is_empty() {
        return CutPointResult {
            first_kept_entry_index: start_index,
            turn_start_index: None,
            is_split_turn: false,
        };
    }
    let mut accumulated = 0u64;
    let mut cut_index = cut_points[0];
    for (i, entry) in entries
        .iter()
        .enumerate()
        .take(end_index.min(entries.len()))
        .skip(start_index)
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
    {
        let FileEntry::Message { message, .. } = entry else {
            continue;
        };
        accumulated = accumulated.saturating_add(estimate_tokens(message));
        if accumulated >= keep_recent_tokens {
            cut_index = *cut_points.last().unwrap();
            for &point in &cut_points {
                if point >= i {
                    cut_index = point;
                    break;
                }
            }
            break;
        }
    }
    // Walk back to a message or compaction boundary.
    while cut_index > start_index {
        match &entries[cut_index - 1] {
            FileEntry::Compaction { .. } | FileEntry::Message { .. } => break,
            _ => cut_index -= 1,
        }
    }
    let is_user_message = matches!(
        &entries[cut_index],
        FileEntry::Message {
            message: AgentMessage::User(_),
            ..
        }
    );
    let turn_start_index = if is_user_message {
        None
    } else {
        find_turn_start_index(entries, cut_index, start_index)
    };
    CutPointResult {
        first_kept_entry_index: cut_index,
        is_split_turn: !is_user_message && turn_start_index.is_some(),
        turn_start_index,
    }
}

const SUMMARIZATION_PROMPT: &str = "The messages above are a conversation to summarize. Create a structured context checkpoint summary that another LLM will use to continue the work.\n\nUse this EXACT format:\n\n## Goal\n[What is the user trying to accomplish? Can be multiple items if the session covers different tasks.]\n\n## Constraints & Preferences\n- [Any constraints, preferences, or requirements mentioned by user]\n- [Or \"(none)\" if none were mentioned]\n\n## Progress\n### Done\n- [x] [Completed tasks/changes]\n\n### In Progress\n- [ ] [Current work]\n\n### Blocked\n- [Issues preventing progress, if any]\n\n## Outstanding Work\n- [Running subagents: name / task / status (recovery pointer: (job-list kind: \"agents\" children: #t))]\n- [Background bash handles: command / status (recovery: the [bash-done] notification; a lost handle cannot be re-awaited)]\n- [Active heartbeats and the goal: schedule / objective (recovery pointers: (event-list kind: \"heartbeat\") and (goal))]\n- [Or \"(none)\" if nothing is in flight]\n\n## Key Decisions\n- **[Decision]**: [Brief rationale]\n\n## Interfaces\n- [File paths, function signatures, commands that worked, and data shapes the work relies on, exact]\n\n## Next Steps\n1. [Ordered list of what should happen next]\n\n## Critical Context\n- [Any data, examples, or references needed to continue]\n- [Or \"(none)\" if not applicable]\n\nKeep each section concise. Preserve exact file paths, function names, and error messages.";

/// Both summary templates end in it: a summary is judged by what the next
/// model can reuse, so it asks for structure and forbids transcript copies.
const REUSABLE_STRUCTURE_RULE: &str = "Write reusable structure, not a transcript: every line should be something the next model can act on — a decision with its reason, a constraint, an interface, a result, or open work. Do not copy conversation passages, tool output, logs, or code blocks; state the fact they establish in one line, keeping file paths, identifiers, commands, and error messages exact. List constraints briefly: after your summary the harness appends the user's own messages verbatim, newest first, and the goal, open todos, and last failure it recorded.";

const KERNEL_PERSIST_SUMMARY_NOTE: &str = "Note: the Scheme kernel keeps running after this summary — every function and variable your `eval` cells defined stays available. The cells that defined them won't appear above, so record in the summary any names worth remembering so you reuse them instead of redefining them.";

/// A split turn keeps its suffix; this prompt summarizes the cut turn's
/// prefix for the retained recent work.
pub const TURN_PREFIX_SUMMARIZATION_PROMPT: &str = "This is the PREFIX of a turn that was too large to keep. The SUFFIX (recent work) is retained.\n\nSummarize the prefix to provide context for the retained suffix:\n\n## Original Request\n[What did the user ask for in this turn?]\n\n## Early Progress\n- [Key decisions and work done in the prefix]\n\n## Outstanding Work\n- [Running subagents, background bash handles, active heartbeats/goal started in the prefix and still in flight; or \"(none)\"]\n\n## Context for Suffix\n- [Information needed to understand the retained recent work]\n\nDo not copy tool output, logs, or code from the prefix; state what they established. Be concise. Focus on what's needed to understand the kept suffix.";

/// The update template: the new messages are newer than the previous
/// summary, so where they disagree the new messages win and the stale
/// entry is replaced, never kept beside its correction.
const UPDATE_SUMMARIZATION_PROMPT: &str = "The messages above are NEW conversation messages to incorporate into the existing summary provided in <previous-summary> tags. They are newer than that summary.\n\nUpdate it into one summary. RULES:\n- The new messages take precedence over the previous summary. Where they change, reverse, or correct something it says (a constraint, a decision, a plan, the state of a file or a test), write only the newer version: replace the old entry, do not list the old and the new side by side, and do not mention the old one\n- Keep everything else in the previous summary that the new messages leave standing\n- Carry forward only the user's requests and questions that are still unanswered or still need work; drop the ones the work has answered or finished\n- ADD new progress, decisions, and context from the new messages\n- UPDATE the Progress section: move items from \"In Progress\" to \"Done\" when completed\n- UPDATE \"Next Steps\" based on what was accomplished\n- Keep exact file paths, function names, and error messages\n- UPDATE the Outstanding Work section from the new messages: in-flight subagents, background bash handles, heartbeats, and the goal\n- Remove what is no longer relevant to continuing the work\n\nUse this EXACT format:\n\n## Goal\n[The goals still open; add new ones if the task expanded, drop the ones finished or withdrawn]\n\n## Constraints & Preferences\n- [The constraints in force now: a newer one replaces the one it overrides]\n\n## Progress\n### Done\n- [x] [Include previously done items AND newly completed items]\n\n### In Progress\n- [ ] [Current work - update based on progress]\n\n### Blocked\n- [Current blockers - remove if resolved]\n\n## Outstanding Work\n- [In-flight subagents, background bash handles, heartbeats, and the goal, with statuses from the new messages]\n\n## Key Decisions\n- **[Decision]**: [Brief rationale] (the decisions in force: a reversed decision is replaced by the newer one)\n\n## Interfaces\n- [The paths, signatures, commands, and data shapes still in use; add new ones]\n\n## Next Steps\n1. [Update based on current state]\n\n## Critical Context\n- [Context still needed to continue; add new if needed]\n\nKeep each section concise. Preserve exact file paths, function names, and error messages.";

/// The retry instruction for a summary the output cap cut off: the retry
/// wire call appends it as one more text block on the summarization request.
pub(crate) const SHORTER_SUMMARY_INSTRUCTION: &str = "Your previous summary was cut off at the output limit. Write a shorter summary that fits: keep every required section and compress the detail.";

/// The line a twice-capped summary commits behind: the retry's text still
/// replaces the transcript, so it rides in front of this disclosure.
pub(crate) const SUMMARY_TRUNCATED_MARKER: &str =
    "[summary truncated: earlier detail may be missing]";

/// The instruction part of the summarization prompt (initial or update
/// template, user instructions, kernel persistence note).
#[must_use]
pub fn build_summarization_prompt(
    custom_instructions: Option<&str>,
    previous_summary: Option<&str>,
) -> String {
    let mut base = if previous_summary.is_some() {
        UPDATE_SUMMARIZATION_PROMPT
    } else {
        SUMMARIZATION_PROMPT
    }
    .to_string();
    let _ = write!(base, "\n\n{REUSABLE_STRUCTURE_RULE}");
    if let Some(custom_instructions) = custom_instructions {
        let _ = write!(base,
            "\n\n<user-instructions>\nThe user provided these instructions for this summary. Follow them with high priority while keeping the section format above: emphasize what they ask to focus on, and preserve verbatim anything they ask to remember.\n{custom_instructions}\n</user-instructions>"
        );
    }
    format!("{base}\n\n{KERNEL_PERSIST_SUMMARY_NOTE}")
}

#[cfg(test)]
mod tests {
    use super::*;
    use pa_types::session::EntryBase;

    fn message_entry(id: &str, parent: &str, message: AgentMessage) -> FileEntry {
        FileEntry::Message {
            message,
            base: EntryBase {
                id: Some(id.to_string()),
                parent_id: Some(parent.to_string()),
                timestamp: Some("2024-01-01T00:00:00.000Z".to_string()),
                rest: serde_json::Map::default(),
            },
        }
    }

    fn user_entry(id: &str, parent: &str, text: &str) -> FileEntry {
        message_entry(
            id,
            parent,
            AgentMessage::User(pa_types::ai::UserMessage {
                content: pa_types::ai::UserContent::Text(text.to_string()),
                timestamp: 0,
                rest: serde_json::Map::default(),
            }),
        )
    }

    fn assistant_entry(id: &str, parent: &str) -> FileEntry {
        message_entry(
            id,
            parent,
            AgentMessage::Assistant(pa_types::ai::AssistantMessage {
                content: vec![pa_types::ai::AssistantContentBlock::Text(
                    pa_types::ai::TextContent {
                        text: "ok".to_string(),
                        text_signature: None,
                        rest: serde_json::Map::default(),
                    },
                )],
                api: "openai-completions".to_string(),
                provider: "p".to_string(),
                model: "m".to_string(),
                response_model: None,
                response_id: None,
                diagnostics: None,
                usage: pa_types::ai::Usage {
                    input: 100,
                    output: 50,
                    cache_read: 0,
                    cache_write: 0,
                    total_tokens: 150,
                    cost: pa_types::ai::UsageCost::default(),
                    billing: None,
                },
                stop_reason: pa_types::ai::StopReason::Stop,
                stop_reason_raw: None,
                error_message: None,
                timestamp: 0,
                rest: serde_json::Map::default(),
            }),
        )
    }

    fn user_message(text: &str, timestamp: u64) -> AgentMessage {
        AgentMessage::User(pa_types::ai::UserMessage {
            content: pa_types::ai::UserContent::Text(text.to_string()),
            timestamp,
            rest: serde_json::Map::default(),
        })
    }

    fn assistant_message(usage_total: u64, timestamp: u64) -> AgentMessage {
        AgentMessage::Assistant(pa_types::ai::AssistantMessage {
            content: vec![pa_types::ai::AssistantContentBlock::Text(
                pa_types::ai::TextContent {
                    text: "ok".to_string(),
                    text_signature: None,
                    rest: serde_json::Map::default(),
                },
            )],
            api: "openai-completions".to_string(),
            provider: "p".to_string(),
            model: "m".to_string(),
            response_model: None,
            response_id: None,
            diagnostics: None,
            usage: pa_types::ai::Usage {
                input: usage_total,
                output: 0,
                cache_read: 0,
                cache_write: 0,
                total_tokens: usage_total,
                cost: pa_types::ai::UsageCost::default(),
                billing: None,
            },
            stop_reason: pa_types::ai::StopReason::Stop,
            stop_reason_raw: None,
            error_message: None,
            timestamp,
            rest: serde_json::Map::default(),
        })
    }

    fn compaction_summary(timestamp: u64) -> AgentMessage {
        AgentMessage::CompactionSummary(pa_types::session::CompactionSummaryMessage {
            summary: "the story so far".to_string(),
            tokens_before: 100,
            retained_message_count: None,
            custom_instructions: None,
            harness_digest: None,
            harness_state_fingerprint: None,
            native: None,
            timestamp,
        })
    }

    #[test]
    fn estimate_context_tokens_anchors_on_the_last_valid_usage() {
        let messages = vec![
            user_message("turn one", 1),
            assistant_message(1_000, 2),
            user_message("12345678", 3), // 8 chars -> 2 trailing tokens
        ];
        let estimate = estimate_context_tokens(&messages, ImageCosting::Flat);
        assert_eq!(estimate.last_usage_index, Some(1));
        assert_eq!(estimate.tokens, 1_002);
        let messages = vec![user_message("12345678", 1)];
        let estimate = estimate_context_tokens(&messages, ImageCosting::Flat);
        assert_eq!(estimate.last_usage_index, None);
        assert_eq!(estimate.tokens, 2);
    }

    #[test]
    fn threshold_crosses_the_reserve_headroom() {
        // 126_010 tokens on a 128k window with a 127_500 reserve leaves
        // a 500-token combined ceiling — the crossing fires.
        let settings = CompactionSettings {
            threshold_percent: 95.0,
            enabled: true,
            reserve_tokens: 127_500,
            keep_recent_tokens: 10,
            strategy: CompactionStrategy::Summary,
            background_percent: None,
            native: true,
        };
        let messages = vec![
            user_message("f14 auto seed turn", 1),
            assistant_message(110, 2),
            user_message("f14 threshold crossing turn", 3),
            assistant_message(126_010, 4),
        ];
        assert!(threshold_compaction_due(
            &messages,
            128_000,
            0,
            &settings,
            ImageCosting::Flat
        ));
        let messages = vec![
            user_message("f14 auto seed turn", 1),
            assistant_message(110, 2),
        ];
        assert!(!threshold_compaction_due(
            &messages,
            128_000,
            0,
            &settings,
            ImageCosting::Flat
        ));
        let disabled = CompactionSettings {
            threshold_percent: 95.0,
            enabled: false,
            reserve_tokens: 127_500,
            keep_recent_tokens: 10,
            strategy: CompactionStrategy::Summary,
            background_percent: None,
            native: true,
        };
        assert!(!threshold_compaction_due(
            &messages,
            128_000,
            0,
            &disabled,
            ImageCosting::Flat
        ));
        assert!(!threshold_compaction_due(
            &messages,
            0,
            0,
            &settings,
            ImageCosting::Flat
        ));
    }

    #[test]
    fn threshold_fires_before_a_combined_limit_overflow() {
        // The live 400 shape: 1_017_457 input tokens under the old trigger
        // (window - reserve = 1_032_192) but over the combined ceiling once the
        // 32_000 requested output no longer fits — the new trigger fires first.
        let settings = CompactionSettings::default();
        let messages = vec![
            user_message("live session turn", 1),
            assistant_message(1_017_457, 2),
        ];
        assert!(threshold_compaction_due(
            &messages,
            1_048_576,
            32_000,
            &settings,
            ImageCosting::Flat
        ));
        let messages = vec![
            user_message("live session turn", 1),
            assistant_message(990_000, 2),
        ];
        assert!(!threshold_compaction_due(
            &messages,
            1_048_576,
            32_000,
            &settings,
            ImageCosting::Flat
        ));
        // A 64k output budget pushes the combined ceiling below the percentage
        // one (1_048_576 - 65_536 - 16_384 = 966_656): 970_000 fires on the
        // combined ceiling alone — under the old reserve line AND 95% of the window.
        let messages = vec![
            user_message("live session turn", 1),
            assistant_message(970_000, 2),
        ];
        assert!(threshold_compaction_due(
            &messages,
            1_048_576,
            65_536,
            &settings,
            ImageCosting::Flat
        ));
        assert!(!threshold_compaction_due(
            &messages,
            1_048_576,
            0,
            &settings,
            ImageCosting::Flat
        ));
    }

    #[test]
    fn threshold_percentage_ceiling_guards_large_windows() {
        // Past 95% of a large window the percentage ceiling fires before
        // the combined ceiling (1_048_576 * 0.95 = 996_147).
        let settings = CompactionSettings::default();
        assert!(should_compact(996_148, 1_048_576, 32_000, &settings));
        assert!(!should_compact(996_000, 1_048_576, 32_000, &settings));
    }

    #[test]
    fn threshold_combined_ceiling_guards_small_windows() {
        // A 128k window with a 32k output budget: pure 95% (124_518) would under-reserve
        // — the combined ceiling (131_072 - 32_768 - 16_384 = 81_920) comes first.
        let settings = CompactionSettings::default();
        assert_eq!(compaction_threshold(131_072, 32_768, &settings), 81_920);
        assert!(should_compact(82_000, 131_072, 32_768, &settings));
        assert!(!should_compact(81_000, 131_072, 32_768, &settings));
    }

    #[test]
    fn threshold_headroom_floor_covers_estimate_error() {
        // A tiny reserve still keeps the 4_096 estimate-error floor:
        // 131_072 - 32_768 - 4_096 = 94_208 < the 95% ceiling.
        let settings = CompactionSettings {
            threshold_percent: 95.0,
            enabled: true,
            reserve_tokens: 1,
            keep_recent_tokens: 10,
            strategy: CompactionStrategy::Summary,
            background_percent: None,
            native: true,
        };
        assert_eq!(compaction_threshold(131_072, 32_768, &settings), 94_208);
        // An output budget that cannot fit any context disables the
        // trigger.
        assert_eq!(
            compaction_threshold(128_000, 124_000, &CompactionSettings::default()),
            0
        );
        assert!(!should_compact(
            126_000,
            128_000,
            124_000,
            &CompactionSettings::default()
        ));
    }

    #[test]
    fn stale_pre_compaction_usage_never_retriggers() {
        let settings = CompactionSettings {
            threshold_percent: 95.0,
            enabled: true,
            reserve_tokens: 127_500,
            keep_recent_tokens: 10,
            strategy: CompactionStrategy::Summary,
            background_percent: None,
            native: true,
        };
        let messages = vec![
            compaction_summary(10),
            user_message("kept turn", 5),
            assistant_message(126_010, 6),
        ];
        assert!(!threshold_compaction_due(
            &messages,
            128_000,
            0,
            &settings,
            ImageCosting::Flat
        ));
        let messages = vec![
            compaction_summary(10),
            user_message("new turn", 11),
            assistant_message(126_010, 12),
        ];
        assert!(threshold_compaction_due(
            &messages,
            128_000,
            0,
            &settings,
            ImageCosting::Flat
        ));
    }

    #[test]
    fn token_estimation() {
        let user = AgentMessage::User(pa_types::ai::UserMessage {
            content: pa_types::ai::UserContent::Text("12345678".to_string()), // 8 chars -> 2 tokens
            timestamp: 0,
            rest: serde_json::Map::default(),
        });
        assert_eq!(estimate_tokens(&user), 2);
        let usage = pa_types::ai::Usage {
            input: 10,
            output: 5,
            cache_read: 1,
            cache_write: 1,
            total_tokens: 100,
            cost: pa_types::ai::UsageCost::default(),
            billing: None,
        };
        assert_eq!(calculate_context_tokens(&usage), 100);
    }

    #[test]
    fn should_compact_threshold() {
        let settings = CompactionSettings::default();
        assert!(should_compact(120_000, 128_000, 0, &settings)); // > 128k - 16k
        assert!(!should_compact(100_000, 128_000, 0, &settings));
        let disabled = CompactionSettings {
            enabled: false,
            ..settings
        };
        assert!(!should_compact(200_000, 128_000, 0, &disabled));
        assert!(!should_compact(1, 0, 0, &settings));
    }

    #[test]
    fn cut_points_never_tool_results() {
        let entries = vec![
            user_entry("u1", "root", "hello there"),
            assistant_entry("a1", "u1"),
            message_entry(
                "t1",
                "a1",
                AgentMessage::ToolResult(pa_types::ai::ToolResultMessage {
                    tool_call_id: "c".to_string(),
                    tool_name: "bash".to_string(),
                    content: vec![pa_types::ai::UserContentBlock::Text(
                        pa_types::ai::TextContent {
                            text: "result".to_string(),
                            text_signature: None,
                            rest: serde_json::Map::default(),
                        },
                    )],
                    details: None,
                    is_error: false,
                    timestamp: 0,
                    rest: serde_json::Map::default(),
                }),
            ),
        ];
        let points = find_valid_cut_points(&entries, 0, 3);
        assert_eq!(points, vec![0, 1]);
    }

    #[test]
    fn cut_point_keeps_recent_tokens() {
        let entries = vec![
            user_entry("u1", "root", "turn one"),
            assistant_entry("a1", "u1"),
            user_entry("u2", "a1", "turn two"),
            assistant_entry("a2", "u2"),
            user_entry("u3", "a2", "turn three"),
        ];
        let keep_all = find_cut_point(&entries, 0, 5, 10_000);
        assert_eq!(keep_all.first_kept_entry_index, 0);
        assert!(!keep_all.is_split_turn);
        let keep_little = find_cut_point(&entries, 0, 5, 1);
        assert!(keep_little.first_kept_entry_index > 0);
        assert!(!keep_little.is_split_turn);

        // An assistant-final session cuts mid-turn.
        let assistant_final = vec![
            user_entry("u1", "root", "turn one"),
            assistant_entry("a1", "u1"),
            user_entry("u2", "a1", "turn two"),
            assistant_entry("a2", "u2"),
        ];
        let keep_small = find_cut_point(&assistant_final, 0, 4, 1);
        assert!(keep_small.is_split_turn);
        assert_eq!(keep_small.turn_start_index, Some(2));
    }

    #[test]
    fn summarization_prompt_shapes() {
        let initial = build_summarization_prompt(None, None);
        assert!(initial.contains("Create a structured context checkpoint summary"));
        assert!(initial.contains("the Scheme kernel keeps running"));
        let update = build_summarization_prompt(None, Some("old summary"));
        assert!(update.contains("NEW conversation messages to incorporate"));
        let custom = build_summarization_prompt(Some("focus on tests"), None);
        assert!(custom.contains("<user-instructions>\nThe user provided these instructions"));
        assert!(custom.contains("focus on tests"));
    }

    #[test]
    fn summarization_request_carries_outstanding_work() {
        let messages = vec![user_message("explore the widget", 0)];
        let request = crate::session_engine::compaction_exec::build_summarization_request(
            &messages, None, None, None, 0,
        );
        let text = match &request[0] {
            AgentMessage::User(user) => user.content.text(),
            _ => panic!("expected a user message"),
        };
        assert!(text.contains("## Outstanding Work"));
        assert!(text.contains(r#"(job-list kind: "agents" children: #t)"#));
        assert!(text.contains("the [bash-done] notification"));
        assert!(text.contains("(event-list kind: \"heartbeat\")"));

        let update = crate::session_engine::compaction_exec::build_summarization_request(
            &messages,
            None,
            Some("previous summary"),
            None,
            0,
        );
        let update_text = match &update[0] {
            AgentMessage::User(user) => user.content.text(),
            _ => panic!("expected a user message"),
        };
        assert!(update_text.contains("## Outstanding Work"));
        assert!(update_text.contains("UPDATE the Outstanding Work section"));
    }

    #[test]
    fn last_assistant_usage_skips_aborted() {
        let entries = vec![
            assistant_entry("a1", "root"),
            message_entry(
                "a2",
                "a1",
                AgentMessage::Assistant(pa_types::ai::AssistantMessage {
                    content: vec![],
                    api: "openai-completions".to_string(),
                    provider: "p".to_string(),
                    model: "m".to_string(),
                    response_model: None,
                    response_id: None,
                    diagnostics: None,
                    usage: pa_types::ai::Usage {
                        input: 1,
                        output: 1,
                        cache_read: 0,
                        cache_write: 0,
                        total_tokens: 2,
                        cost: pa_types::ai::UsageCost::default(),
                        billing: None,
                    },
                    stop_reason: pa_types::ai::StopReason::Aborted,
                    stop_reason_raw: None,
                    error_message: None,
                    timestamp: 0,
                    rest: serde_json::Map::default(),
                }),
            ),
        ];
        let usage = get_last_assistant_usage(&entries).unwrap();
        assert_eq!(usage.total_tokens, 150);
    }
}
