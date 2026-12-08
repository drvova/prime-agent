//! LLM-facing message conversion (TS `convertToLlm` plus the message
//! presentation constants).

use super::agent_messaging::sanitize_message_header_value;
use crate::cron::AgentCronJob;
use pa_types::ai::{
    AssistantMessage, TextContent, ToolResultMessage, UserContent, UserContentBlock, UserMessage,
};
use pa_types::session::AgentMessage;
use std::fmt::Write as _;

pub const COMPACTION_SUMMARY_PREFIX: &str = "[compaction-summary]\n\nThe conversation history before this point was compacted into the following summary.\nThe retained messages below are authoritative; this summary may lag behind them.\nBackground work may have progressed during compaction; treat resource statuses as last-observed and refresh them before relying on them.\n\n<summary>\n";
pub const COMPACTION_SUMMARY_SUFFIX: &str = "\n</summary>";
pub const BRANCH_SUMMARY_PREFIX: &str = "[branch-summary]\n\nThe following is a summary of a branch that this conversation came back from:\n\n<summary>\n";
pub const BRANCH_SUMMARY_SUFFIX: &str = "\n</summary>";
pub const HARNESS_DIGEST_PREFIX: &str = "[harness-digest]\n\nThe persistent memories produced across this session so far:\n\n<harness_state>\n";
pub const HARNESS_DIGEST_SUFFIX: &str = "\n</harness_state>";

pub use pa_types::slash_commands::{
    SESSION_SLASH_COMMAND_CUSTOM_TYPE, SESSION_SLASH_COMMAND_RESULT_CUSTOM_TYPE,
};
pub const COMPACTION_OUTCOME_CUSTOM_TYPE: &str = "compaction_outcome";
pub const REFINEMENT_OUTCOME_CUSTOM_TYPE: &str = "refinement_outcome";
pub const REFINEMENT_NOTICE_CUSTOM_TYPE: &str = "refinement_notice";
/// The durable single-row disclosure of one provider-retry episode (SANCTIONED
/// DIVERGENCE, operator ruling 2026-09-23): a user-facing disclosure, never
/// model context — `convert_to_llm` drops it.
pub const PROVIDER_RETRY_OUTCOME_CUSTOM_TYPE: &str = "provider_retry_outcome";
/// TS `MCP_CONNECTION_OUTCOME_CUSTOM_TYPE`: the durable row an MCP
/// connect/disconnect leaves in the transcript (produced by the TS-era
/// daemon; the row is bookkeeping, never model context).
pub const MCP_CONNECTION_OUTCOME_CUSTOM_TYPE: &str = "mcp_connection_outcome";
pub const HEARTBEAT_PROMPT_CUSTOM_TYPE: &str = "heartbeat_prompt";
/// The durable row a detached kernel bash completion admits as the
/// woken turn's injected prompt.
pub const ASYNC_BASH_COMPLETION_CUSTOM_TYPE: &str = "async_bash_completion";
/// The durable row a background command that has gone quiet (`bash.quiet`)
/// admits as the woken turn's injected prompt.
pub const ASYNC_BASH_QUIET_CUSTOM_TYPE: &str = "async_bash_quiet";
/// The durable row a backgrounded kernel cell's end (`cell.completed`)
/// admits as the woken turn's injected prompt.
pub const ASYNC_CELL_COMPLETION_CUSTOM_TYPE: &str = "async_cell_completion";
/// The row that appends a subdirectory's AGENTS.md (or CLAUDE.md) to the conversation the first
/// time a cell works under it (`session_engine::nested_context`).
pub const NESTED_CONTEXT_CUSTOM_TYPE: &str = "nested_context_file";
/// TS `SESSION_RENAMED_CUSTOM_TYPE` (#2529): the displayed notice a
/// rename that changed an existing name leaves in the renamed session's
/// transcript.
pub const SESSION_RENAMED_CUSTOM_TYPE: &str = "session_renamed";
/// TS `ASYNC_BASH_COMPLETION_PREVIEW_LABEL`: the queue-strip label the
/// notice's queued row carries (the TUI renders it with its own label,
/// no lane prefix).
pub const ASYNC_BASH_COMPLETION_PREVIEW_LABEL: &str = "Background command finished";
/// The queue-strip label a quiet background command's row carries.
pub const ASYNC_BASH_QUIET_PREVIEW_LABEL: &str = "Background command quiet";
/// The queue-strip label a backgrounded cell's completion row carries.
pub const ASYNC_CELL_COMPLETION_PREVIEW_LABEL: &str = "Background cell finished";
/// The row one acceptance-check round leaves (`better` checks at turn end): a failure steers it
/// onto the session, a pass only records it.
pub const BETTER_CHECKS_CUSTOM_TYPE: &str = "better_acceptance_checks";
/// The queue-strip label a failed acceptance-check round's queued row carries.
pub const BETTER_CHECKS_PREVIEW_LABEL: &str = "Acceptance checks";
/// The custom type of the row that continues a reply cut off at the output
/// limit. It is model context (a user-role turn) and hidden in the chat
/// (`display: false`): the cut reply and its continuation are what the user
/// reads.
pub const OUTPUT_LIMIT_CONTINUATION_CUSTOM_TYPE: &str = "output_limit_continuation";
/// What the model is told after its reply was cut off at the output limit.
/// The cut reply stays in the context, so the model can pick up where it
/// stopped; the advice is the one the cut tool calls' results already give
/// (pa-agent `execute_tool_calls`). Admitted by
/// `AgentSession::continue_after_output_limit`.
pub const OUTPUT_LIMIT_CONTINUATION_TEXT: &str = "[output-limit] Your reply was cut off at the output limit. Continue from where it stopped; do not repeat or recap what you already wrote. If the remaining work is large, split it into smaller eval cells, or write long text to a file in parts.";
/// The custom type of the row that continues a reply whose response stream
/// dropped inside its text (`session_engine::provider_retry::STREAM_DROP_KIND`).
/// Model context (a user-role turn) hidden in the chat, like the output-limit
/// continuation. Admitted by `AgentSession::continue_after_stream_drop`.
pub const STREAM_DROP_CONTINUATION_CUSTOM_TYPE: &str = "stream_drop_continuation";
/// What the model is told after its reply's stream dropped: the cut text
/// stays in the context as its reply, so it can pick up where it stopped.
pub const STREAM_DROP_CONTINUATION_TEXT: &str = "[stream-drop] The connection dropped while your reply was streaming, so it was cut off. Continue from exactly where it stopped; do not repeat or recap what you already wrote.";
/// The custom type of the row that continues a run whose final reply stalled
/// (`session_engine::stalled_reply`): it announced a step it never took, or
/// wrote its tool call as text. Like the output-limit continuation it is
/// model context (a user-role turn) hidden in the chat; its text is the
/// stall's guidance and its `details.stall` the stall's kind. Admitted by the
/// retry driver's `TurnAttempt::ContinueAfterStalledReply`.
pub const STALLED_REPLY_RECOVERY_CUSTOM_TYPE: &str = "stalled_reply_recovery";
/// The queue-strip preview label for a parked heartbeat fire; the queued row reads
/// `Heartbeat prompt: <content>` instead of the lane-labeled preview.
pub const HEARTBEAT_PROMPT_PREVIEW_LABEL: &str = "Heartbeat prompt";

/// Why an unsuccessful compaction ran.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CompactionOutcomeReason {
    Threshold,
    Overflow,
    Requested,
}

impl CompactionOutcomeReason {
    /// The wire `reason` string: the outcome row's `details.reason` and the
    /// `compaction_end` event's `reason`.
    #[must_use]
    pub fn wire(self) -> &'static str {
        match self {
            Self::Threshold => "threshold",
            Self::Overflow => "overflow",
            Self::Requested => "requested",
        }
    }
}

/// How an unsuccessful compaction ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CompactionOutcomeKind {
    /// Nothing to summarize (TS `CompactionSkippedError`).
    Skipped,
    /// Aborted mid-run.
    Cancelled,
    /// The summarization failed.
    Failed,
    /// Compaction cannot get the context under its threshold, so automatic
    /// compaction stopped for the run (`super::compaction_refill`).
    Unreducible,
}

impl CompactionOutcomeKind {
    /// The wire `outcome` string: the outcome row's `details.outcome`.
    #[must_use]
    pub fn wire(self) -> &'static str {
        match self {
            Self::Skipped => "skipped",
            Self::Cancelled => "cancelled",
            Self::Failed => "failed",
            Self::Unreducible => "unreducible",
        }
    }
}

fn now_millis() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |duration| duration.as_millis() as u64)
}

/// The ONE line a recovered episode leaves in the chat, replacing the
/// per-attempt error rows TS keeps.
#[must_use]
pub fn provider_retry_recovered_text(attempts: u32, last_error: &str) -> String {
    format!("Recovered after {attempts} retries: {last_error}")
}

/// The terminal-line text of a retry episode that gave up: the same text the TS
/// `auto_retry_end` live row carries. A zero-attempt failure never retried — TS
/// never emits this shape.
#[must_use]
pub fn provider_retry_exhausted_text(attempts: u32, final_error: &str) -> String {
    if attempts == 0 {
        format!("\u{26a0} Error: {final_error}")
    } else {
        format!("\u{26a0} Error: Retry failed after {attempts} attempts: {final_error}")
    }
}

/// The durable disclosure row of one provider-retry episode.
#[must_use]
pub fn create_provider_retry_outcome_message(
    success: bool,
    attempts: u32,
    error: &str,
) -> pa_types::session::CustomMessage {
    let content = if success {
        provider_retry_recovered_text(attempts, error)
    } else {
        provider_retry_exhausted_text(attempts, error)
    };
    pa_types::session::CustomMessage {
        custom_type: PROVIDER_RETRY_OUTCOME_CUSTOM_TYPE.to_string(),
        content: UserContent::Text(content),
        display: true,
        details: Some(serde_json::json!({
            "success": success,
            "attempts": attempts,
            "finalError": error,
        })),
        timestamp: now_millis(),
        rest: serde_json::Map::default(),
    }
}

/// The durable disclosure row for an unsuccessful compaction: never
/// model context — `convert_to_llm` drops it, so the KV-cacheable
/// prefix is unaffected.
#[must_use]
pub fn create_compaction_outcome_message(
    content: &str,
    reason: CompactionOutcomeReason,
    outcome: CompactionOutcomeKind,
) -> pa_types::session::CustomMessage {
    pa_types::session::CustomMessage {
        custom_type: COMPACTION_OUTCOME_CUSTOM_TYPE.to_string(),
        content: UserContent::Text(content.to_string()),
        display: true,
        details: Some(serde_json::json!({
            "reason": reason.wire(),
            "outcome": outcome.wire(),
        })),
        timestamp: now_millis(),
        rest: serde_json::Map::default(),
    }
}

/// The durable heartbeat delivery row: the job's prompt under the `[heartbeat:
/// <schedule> run#<n>]` header, with the run bookkeeping in details.
#[must_use]
pub fn create_heartbeat_prompt_message(
    job: &AgentCronJob,
    timestamp: u64,
) -> pa_types::session::CustomMessage {
    let schedule = sanitize_message_header_value(&job.schedule.expression);
    let content = format!(
        "[heartbeat: {schedule} run#{}]\n\n{}",
        job.run_count, job.prompt
    );
    // The details block mirrors the TS JSON exactly: the fixed keys in the TS
    // order, and the optional `nextRunAt`/`lastRunAt` omitted while undefined (TS
    // `JSON.stringify` drops undefined fields, so a first fire carries no `lastRunAt`).
    let mut details = serde_json::Map::new();
    details.insert("jobId".to_string(), serde_json::json!(job.id));
    details.insert(
        "schedule".to_string(),
        serde_json::json!(job.schedule.expression),
    );
    details.insert(
        "status".to_string(),
        serde_json::to_value(job.status).unwrap_or(serde_json::Value::Null),
    );
    details.insert("runCount".to_string(), serde_json::json!(job.run_count));
    if let Some(next_run_at) = &job.next_run_at {
        details.insert("nextRunAt".to_string(), serde_json::json!(next_run_at));
    }
    if let Some(last_run_at) = &job.last_run_at {
        details.insert("lastRunAt".to_string(), serde_json::json!(last_run_at));
    }
    pa_types::session::CustomMessage {
        custom_type: HEARTBEAT_PROMPT_CUSTOM_TYPE.to_string(),
        content: UserContent::Text(content),
        display: true,
        details: Some(serde_json::Value::Object(details)),
        timestamp,
        rest: serde_json::Map::default(),
    }
}

/// The newest output a finished background job's notice carries (the kernel
/// bounds it to its snapshot tail limits).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BackgroundOutputTail<'a> {
    /// The job's whole output.
    Complete(&'a str),
    /// Only the newest output; older output was cut.
    Truncated(&'a str),
}

/// The notice's output section: none, fenced, or the newest lines with
/// `full` naming where the whole output is.
fn push_output_tail(content: &mut String, output: BackgroundOutputTail<'_>, full: &str) {
    match output {
        BackgroundOutputTail::Complete("") => content.push_str("\n\nOutput: (none)"),
        BackgroundOutputTail::Complete(text) => {
            let _ = write!(content, "\n\nOutput:\n{}", fenced(text));
        }
        BackgroundOutputTail::Truncated(text) => {
            let _ = write!(
                content,
                "\n\nOutput (truncated, newest lines only; {full} for the full output):\n{}",
                fenced(text)
            );
        }
    }
}

/// The detached kernel bash completion notice: the `[bash-done pid:N exit:M]` header,
/// the JSON-encoded command, and the output tail, so the model reads the result
/// without spending a round on reading the job. A later kernel read that reaches the
/// model first withdraws it through its details (`bash.consumed`).
#[must_use]
pub fn create_async_bash_completion_message(
    pid: u32,
    command: &str,
    exit_code: i64,
    output: BackgroundOutputTail<'_>,
    timestamp: u64,
) -> pa_types::session::CustomMessage {
    // TS `JSON.stringify(details.command)`: the quoted, escaped command.
    let encoded_command = serde_json::to_string(command).unwrap_or_default();
    let mut content =
        format!("[bash-done pid:{pid} exit:{exit_code}]\n\nCommand: {encoded_command}");
    push_output_tail(&mut content, output, "`(job-status job)` with the job's id");
    pa_types::session::CustomMessage {
        custom_type: ASYNC_BASH_COMPLETION_CUSTOM_TYPE.to_string(),
        content: UserContent::Text(content),
        display: true,
        details: Some(serde_json::json!({
            "pid": pid,
            "command": command,
            "exitCode": exit_code,
        })),
        timestamp,
        rest: serde_json::Map::default(),
    }
}

/// One finished command of a `[jobs-done]` notice.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FinishedJob<'a> {
    pub pid: u32,
    pub command: &'a str,
    pub exit_code: i64,
    pub output: BackgroundOutputTail<'a>,
}

/// The one notice for the background commands a cell started, once all of
/// them ended: the `[jobs-done count:N failed:F]` header, one table line per
/// command in the order they started (`pid`, exit code, the JSON-encoded
/// command), then each command's output tail under its pid. It rides the
/// `[bash-done]` row type, so it queues, wakes and renders as a completion
/// does; its details list the jobs as `{pid, command, exitCode}`.
#[must_use]
pub fn create_async_jobs_completion_message(
    jobs: &[FinishedJob<'_>],
    timestamp: u64,
) -> pa_types::session::CustomMessage {
    let failed = jobs.iter().filter(|job| job.exit_code != 0).count();
    let mut content = format!("[jobs-done count:{} failed:{failed}]\n", jobs.len());
    for job in jobs {
        let encoded_command = serde_json::to_string(job.command).unwrap_or_default();
        let _ = write!(
            content,
            "\npid:{} exit:{} {encoded_command}",
            job.pid, job.exit_code
        );
    }
    for job in jobs {
        let _ = write!(content, "\n\n## pid:{}", job.pid);
        push_output_tail(
            &mut content,
            job.output,
            "`(job-status job)` with the job's id",
        );
    }
    pa_types::session::CustomMessage {
        custom_type: ASYNC_BASH_COMPLETION_CUSTOM_TYPE.to_string(),
        content: UserContent::Text(content),
        display: true,
        details: Some(serde_json::json!({
            "jobs": jobs
                .iter()
                .map(|job| serde_json::json!({
                    "pid": job.pid,
                    "command": job.command,
                    "exitCode": job.exit_code,
                }))
                .collect::<Vec<_>>(),
        })),
        timestamp,
        rest: serde_json::Map::default(),
    }
}

/// The notice for a detached command that was still running when its kernel
/// ended: the `[bash-lost pid:N]` header, the JSON-encoded command, and what
/// became of it. It rides the `[bash-done]` row type, so it queues, wakes
/// and renders as a completion does; its details carry `lost` in place of an
/// exit code, and `toolCallId` when the model's call `call` was waiting for
/// the command.
#[must_use]
pub fn create_async_bash_lost_message(
    pid: u32,
    command: &str,
    call: Option<&str>,
    timestamp: u64,
) -> pa_types::session::CustomMessage {
    let encoded_command = serde_json::to_string(command).unwrap_or_default();
    let mut details = serde_json::json!({
        "pid": pid,
        "command": command,
        "lost": true,
    });
    if let Some(call) = call {
        details["toolCallId"] = serde_json::json!(call);
    }
    pa_types::session::CustomMessage {
        custom_type: ASYNC_BASH_COMPLETION_CUSTOM_TYPE.to_string(),
        content: UserContent::Text(format!(
            "[bash-lost pid:{pid}]\n\nCommand: {encoded_command}\n\n\
             This command was still running when the session's kernel ended \
             (the session was stopped or restarted, or its host exited), so it \
             was killed and has no result. Start it again if you still need it."
        )),
        display: true,
        details: Some(details),
        timestamp,
        rest: serde_json::Map::default(),
    }
}

/// One still-running background command a `[bash-quiet]` notice names.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct QuietJob {
    /// The kernel's job id, which the `bash-*` functions take.
    pub job: String,
    pub pid: u32,
    pub command: String,
    /// How long it has run, and how long nothing has been heard from it.
    pub elapsed_ms: u64,
    pub quiet_ms: u64,
    /// Its newest output, bounded as a snapshot's is.
    pub output: String,
    pub output_truncated: bool,
}

/// The notice that every background command still running has written
/// nothing for a while: the `[bash-quiet]` header, then each command's job,
/// pid, run and silent time, command and output tail, then what to do. The
/// session hears it only while it is idle.
#[must_use]
pub fn create_async_bash_quiet_message(
    jobs: &[QuietJob],
    timestamp: u64,
) -> pa_types::session::CustomMessage {
    let minutes = |ms: u64| match ms / 60_000 {
        0 => format!("{} s", ms / 1000),
        whole => format!("{whole} min"),
    };
    let quiet = jobs
        .iter()
        .map(|job| job.quiet_ms)
        .min()
        .unwrap_or_default();
    let mut content = format!(
        "[bash-quiet] {} background command{} still running, nothing written for {}",
        jobs.len(),
        if jobs.len() == 1 { "" } else { "s" },
        minutes(quiet)
    );
    for job in jobs {
        let encoded_command = serde_json::to_string(&job.command).unwrap_or_default();
        let _ = write!(
            content,
            "\n\nJob {} (pid {}): running {}, quiet {}\nCommand: {encoded_command}",
            sanitize_message_header_value(&job.job),
            job.pid,
            minutes(job.elapsed_ms),
            minutes(job.quiet_ms),
        );
        push_output_tail(
            &mut content,
            if job.output_truncated {
                BackgroundOutputTail::Truncated(&job.output)
            } else {
                BackgroundOutputTail::Complete(&job.output)
            },
            "`(job-status job)` with the job's id",
        );
    }
    content.push_str(
        "\n\nA command that writes nothing for this long may be stuck (waiting for input, a lock, \
         or the network). Check it with `(job-status job tail: 20)`, or end it with `(job-cancel job)`. If it \
         is only slow, end the turn again: `[bash-done]` still arrives when it finishes, and a \
         command is named in at most three of these notices, each after a longer silence.",
    );
    pa_types::session::CustomMessage {
        custom_type: ASYNC_BASH_QUIET_CUSTOM_TYPE.to_string(),
        content: UserContent::Text(content),
        display: true,
        details: Some(serde_json::json!({
            "jobs": jobs
                .iter()
                .map(|job| serde_json::json!({
                    "job": job.job,
                    "pid": job.pid,
                    "command": job.command,
                    "elapsedMs": job.elapsed_ms,
                    "quietMs": job.quiet_ms,
                }))
                .collect::<Vec<_>>(),
        })),
        timestamp,
        rest: serde_json::Map::default(),
    }
}

/// How a backgrounded kernel cell ended (`cell.completed` `status`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CellEnd {
    Ok,
    Error,
    Interrupted,
}

impl CellEnd {
    /// The kernel's wire word.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Ok => "ok",
            Self::Error => "error",
            Self::Interrupted => "interrupted",
        }
    }
}

/// The backgrounded kernel cell notice: the `[cell-done cell:ID status:S]`
/// header, the value's repr (or the traceback) and the tail of what the cell
/// printed in the background, the same output section `[bash-done]` carries.
/// A later kernel read that reaches the model first withdraws it through its
/// details (`cell.consumed`).
#[must_use]
pub fn create_async_cell_completion_message(
    cell: &str,
    end: CellEnd,
    text: &str,
    output: BackgroundOutputTail<'_>,
    timestamp: u64,
) -> pa_types::session::CustomMessage {
    let header_cell = sanitize_message_header_value(cell);
    let mut content = format!("[cell-done cell:{header_cell} status:{}]", end.as_str());
    let label = match end {
        CellEnd::Ok => "Value",
        CellEnd::Error | CellEnd::Interrupted => "Error",
    };
    let text = text.trim_end_matches('\n');
    if !text.is_empty() {
        let _ = write!(content, "\n\n{label}:\n{}", fenced(text));
    }
    let encoded_cell = serde_json::to_string(cell).unwrap_or_default();
    push_output_tail(
        &mut content,
        output,
        &format!("`(job-status {encoded_cell})`"),
    );
    pa_types::session::CustomMessage {
        custom_type: ASYNC_CELL_COMPLETION_CUSTOM_TYPE.to_string(),
        content: UserContent::Text(content),
        display: true,
        details: Some(serde_json::json!({ "cell": cell, "status": end.as_str() })),
        timestamp,
        rest: serde_json::Map::default(),
    }
}

/// Text in a fenced block whose fence is longer than any backtick run inside it.
fn fenced(text: &str) -> String {
    let longest = text.match_indices('`').fold(0usize, |longest, (index, _)| {
        let mut run = 0usize;
        let mut chars = text[index..].chars();
        while chars.next() == Some('`') {
            run += 1;
        }
        run.max(longest)
    });
    let fence = "`".repeat(longest.max(3).max(longest + 1));
    format!("{fence}\n{text}\n{fence}")
}

/// Bash output rendered as a fenced block (see [`fenced`]).
fn bash_output_to_text(
    output: &str,
    exit_code: Option<i64>,
    cancelled: bool,
    truncated: bool,
    full_output_path: Option<&str>,
) -> String {
    let mut text = if output.is_empty() {
        "(no output)".to_string()
    } else {
        fenced(output)
    };
    if cancelled {
        text.push_str("\n\n(command cancelled)");
    } else if let Some(code) = exit_code {
        if code != 0 {
            let _ = write!(text, "\n\nCommand exited with code {code}");
        }
    }
    if truncated {
        match full_output_path {
            Some(path) => {
                let _ = write!(text, "\n\n[Output truncated. Full output: {path}]");
            }
            None => text.push_str("\n\n[Output truncated.]"),
        }
    }
    text
}

/// Bash execution as user-facing text for LLM context.
#[must_use]
pub fn bash_execution_to_text(message: &pa_types::session::BashExecutionMessage) -> String {
    format!(
        "Ran `{}`\n{}",
        message.command,
        bash_output_to_text(
            &message.output,
            message.exit_code,
            message.cancelled,
            message.truncated,
            message.full_output_path.as_deref(),
        )
    )
}

fn text_block(text: String) -> UserContentBlock {
    UserContentBlock::Text(TextContent {
        text,
        text_signature: None,
        rest: serde_json::Map::default(),
    })
}

/// The LLM message view of session messages: session-only roles become user
/// text turns; bookkeeping custom types drop out entirely.
#[must_use]
pub fn convert_to_llm(messages: &[AgentMessage]) -> Vec<AgentMessage> {
    let mut out = Vec::new();
    for message in messages {
        let converted = match message {
            AgentMessage::BashExecution(bash) => {
                if bash.exclude_from_context.unwrap_or(false) {
                    continue;
                }
                AgentMessage::User(UserMessage {
                    content: UserContent::Blocks(vec![text_block(bash_execution_to_text(bash))]),
                    timestamp: bash.timestamp,
                    rest: serde_json::Map::default(),
                })
            }
            AgentMessage::Custom(custom) => {
                if matches!(
                    custom.custom_type.as_str(),
                    SESSION_SLASH_COMMAND_CUSTOM_TYPE
                        | SESSION_SLASH_COMMAND_RESULT_CUSTOM_TYPE
                        | COMPACTION_OUTCOME_CUSTOM_TYPE
                        | MCP_CONNECTION_OUTCOME_CUSTOM_TYPE
                        | REFINEMENT_OUTCOME_CUSTOM_TYPE
                        | PROVIDER_RETRY_OUTCOME_CUSTOM_TYPE
                        | pa_types::daemon::SESSION_FAULT_CUSTOM_TYPE
                        | crate::prompts::model_prompts::MODEL_PROMPT_ERROR_CUSTOM_TYPE
                ) {
                    continue;
                }
                // TS wraps a string content into a text-part array and
                // passes block content through (the request's cacheable
                // shape is the array either way).
                let content = match custom.content.clone() {
                    UserContent::Text(text) => UserContent::Blocks(vec![text_block(text)]),
                    blocks @ UserContent::Blocks(_) => blocks,
                };
                AgentMessage::User(UserMessage {
                    content,
                    timestamp: custom.timestamp,
                    rest: serde_json::Map::default(),
                })
            }
            AgentMessage::BranchSummary(summary) => AgentMessage::User(UserMessage {
                content: UserContent::Blocks(vec![text_block(format!(
                    "{BRANCH_SUMMARY_PREFIX}{}{BRANCH_SUMMARY_SUFFIX}",
                    summary.summary
                ))]),
                timestamp: summary.timestamp,
                rest: serde_json::Map::default(),
            }),
            AgentMessage::CompactionSummary(summary) => {
                let digest_block = summary.harness_digest.as_deref().map_or_default(|digest| {
                    format!("{HARNESS_DIGEST_PREFIX}{digest}{HARNESS_DIGEST_SUFFIX}\n\n")
                });
                let mut user = UserMessage {
                    content: UserContent::Blocks(vec![text_block(format!(
                        "{digest_block}{COMPACTION_SUMMARY_PREFIX}{}{COMPACTION_SUMMARY_SUFFIX}",
                        summary.summary
                    ))]),
                    timestamp: summary.timestamp,
                    rest: serde_json::Map::default(),
                };
                // The provider's own compaction rides the message: the model that wrote it
                // replays it in place of the text, with the harness digest ahead of the text
                // the summary adds to it.
                if let Some(native) = &summary.native {
                    let mut native = native.clone();
                    native.companion = format!("{digest_block}{}", native.companion);
                    user.set_native_compaction(&native);
                }
                AgentMessage::User(user)
            }
            AgentMessage::User(_) | AgentMessage::Assistant(_) | AgentMessage::ToolResult(_) => {
                message.clone()
            }
        };
        out.push(converted);
    }
    out
}

/// Convenience alias types used by the summarizer call.
pub type LlmAssistantMessage = AssistantMessage;
pub type LlmToolResultMessage = ToolResultMessage;

/// The loop-boundary LLM conversion wired into the agent's seam: standard rows pass
/// through; custom rows cross through the session wire shape so the session conversion
/// rules apply (what lets the harness-digest row ride the loop to the provider).
#[must_use]
pub fn loop_convert_to_llm(
    messages: Vec<pa_agent::types::AgentMessage>,
) -> Vec<pa_agent::types::Message> {
    let mut out = Vec::new();
    for message in messages {
        match message {
            pa_agent::types::AgentMessage::Standard(message) => out.push(message),
            pa_agent::types::AgentMessage::Custom(custom) => {
                let Some(session_message) = custom_message_to_session(&custom) else {
                    continue;
                };
                for converted in convert_to_llm(std::slice::from_ref(&session_message)) {
                    if let Some(message) = session_llm_row_to_loop(&converted) {
                        out.push(message);
                    }
                }
            }
        }
    }
    out
}

/// One loop custom row as its session wire shape, when it matches a known session
/// role; unknown shapes read as unconvertible (TS drops them via the default arm).
fn custom_message_to_session(custom: &pa_agent::types::CustomAgentMessage) -> Option<AgentMessage> {
    let wire = serde_json::to_value(custom).ok()?;
    serde_json::from_value(wire).ok()
}

/// One converted session row back into its loop wire shape (the shared camelCase wire
/// form crosses the pa-core/pa-agent boundary by JSON round-trip).
fn session_llm_row_to_loop(message: &AgentMessage) -> Option<pa_agent::types::Message> {
    serde_json::from_value(serde_json::to_value(message).ok()?).ok()
}

/// The `ConvertToLlmFn` handed to the pa-agent loop: infallible by contract
/// (a failed wire round-trip drops the row, mirroring the TS default arm).
#[must_use]
pub fn engine_convert_to_llm() -> pa_agent::agent_loop::ConvertToLlmFn {
    std::sync::Arc::new(|messages: Vec<pa_agent::types::AgentMessage>| {
        Box::pin(async move { Ok(loop_convert_to_llm(messages)) })
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// SANCTIONED DIVERGENCE, operator ruling 2026-09-23: one durable
    /// line per episode, never model context.
    #[test]
    fn provider_retry_outcome_row_is_the_one_line_and_never_context() {
        let recovered =
            create_provider_retry_outcome_message(true, 3, "429 Too many concurrent requests");
        assert_eq!(recovered.custom_type, PROVIDER_RETRY_OUTCOME_CUSTOM_TYPE);
        assert_eq!(
            recovered.content,
            UserContent::Text(
                "Recovered after 3 retries: 429 Too many concurrent requests".to_string()
            )
        );
        assert!(recovered.display);
        assert_eq!(
            recovered.details,
            Some(serde_json::json!({
                "success": true,
                "attempts": 3,
                "finalError": "429 Too many concurrent requests",
            }))
        );
        let exhausted = create_provider_retry_outcome_message(false, 2, "provider down");
        assert_eq!(
            exhausted.content,
            UserContent::Text(
                "\u{26a0} Error: Retry failed after 2 attempts: provider down".to_string()
            )
        );
        let converted = convert_to_llm(&[AgentMessage::Custom(recovered)]);
        assert!(
            converted.is_empty(),
            "outcome row must not convert to LLM context"
        );
    }

    #[test]
    fn model_prompt_error_row_is_never_context() {
        let message = crate::prompts::model_prompts::model_prompt_error_message(&[
            "/x/model-prompts.toml: bad TOML".to_string(),
        ]);
        assert!(convert_to_llm(&[AgentMessage::Custom(message)]).is_empty());
    }

    /// TS `MCP_CONNECTION_OUTCOME_CUSTOM_TYPE`: the durable MCP
    /// login/disconnect line is bookkeeping, never model context.
    #[test]
    fn mcp_connection_outcome_row_is_never_context() {
        // The literal is the on-disk value a TS-era session file carries.
        let message = pa_types::session::CustomMessage {
            custom_type: "mcp_connection_outcome".to_string(),
            content: UserContent::Text("Connected acme (12 tools verified).".to_string()),
            display: true,
            details: None,
            timestamp: 0,
            rest: serde_json::Map::default(),
        };
        assert!(
            convert_to_llm(&[AgentMessage::Custom(message)]).is_empty(),
            "the MCP connection outcome row must drop out of model context"
        );
    }

    #[test]
    fn bash_output_fences_and_status() {
        let rendered = bash_output_to_text(
            "has `ticks` inside",
            Some(1),
            false,
            true,
            Some("/tmp/full.txt"),
        );
        assert!(rendered.contains("```\nhas `ticks` inside\n```")); // default fence
        assert!(rendered.contains("Command exited with code 1"));
        assert!(rendered.contains("[Output truncated. Full output: /tmp/full.txt]"));
        assert!(bash_output_to_text("", None, false, false, None).contains("(no output)"));
        let cancelled = bash_output_to_text("x", None, true, false, None);
        assert!(cancelled.contains("(command cancelled)"));
        // A 3-backtick run in the output forces a 4-backtick fence.
        let fenced = bash_output_to_text("a ``` b", None, false, false, None);
        assert!(fenced.contains("````\na ``` b\n````"));
    }

    #[test]
    fn conversion_wraps_summaries_and_drops_bookkeeping() {
        let messages = vec![
            AgentMessage::User(UserMessage {
                content: UserContent::Text("keep me".to_string()),
                timestamp: 0,
                rest: serde_json::Map::default(),
            }),
            AgentMessage::Custom(pa_types::session::CustomMessage {
                custom_type: SESSION_SLASH_COMMAND_CUSTOM_TYPE.to_string(),
                content: UserContent::Text("/model".to_string()),
                display: true,
                details: None,
                timestamp: 0,
                rest: serde_json::Map::default(),
            }),
            AgentMessage::Custom(pa_types::session::CustomMessage {
                custom_type: "arbitrary_note".to_string(),
                content: UserContent::Text("a note".to_string()),
                display: true,
                details: None,
                timestamp: 0,
                rest: serde_json::Map::default(),
            }),
            AgentMessage::BranchSummary(pa_types::session::BranchSummaryMessage {
                summary: "the branch".to_string(),
                from_id: "x".to_string(),
                timestamp: 0,
            }),
            AgentMessage::CompactionSummary(pa_types::session::CompactionSummaryMessage {
                summary: "the story".to_string(),
                tokens_before: 1,
                retained_message_count: None,
                custom_instructions: None,
                harness_digest: Some("digest".to_string()),
                harness_state_fingerprint: None,
                native: None,
                timestamp: 0,
            }),
        ];
        let converted = convert_to_llm(&messages);
        assert_eq!(converted.len(), 4);
        assert!(matches!(converted[0], AgentMessage::User(_)));
        let note = match &converted[1] {
            AgentMessage::User(user) => user.content.text(),
            _ => panic!("expected user"),
        };
        assert_eq!(note, "a note");
        let branch = match &converted[2] {
            AgentMessage::User(user) => user.content.text(),
            _ => panic!("expected user"),
        };
        assert!(branch.contains("[branch-summary]"));
        assert!(branch.contains("the branch"));
        let compaction = match &converted[3] {
            AgentMessage::User(user) => user.content.text(),
            _ => panic!("expected user"),
        };
        assert!(compaction.contains("[harness-digest]"));
        assert!(compaction.contains("<harness_state>\ndigest\n</harness_state>"));
        assert!(compaction.contains("[compaction-summary]"));
        assert!(compaction.contains("the story"));
    }

    #[test]
    fn loop_conversion_applies_session_rules_to_custom_rows() {
        let digest_row: pa_agent::types::AgentMessage = serde_json::from_value(serde_json::json!({
            "role": "custom",
            "customType": "harness_digest",
            "content": "[harness-digest]

<harness_state>
state
</harness_state>",
            "display": false,
            "details": { "digest": "state" },
            "timestamp": 5
        }))
        .unwrap();
        let outcome_row: pa_agent::types::AgentMessage =
            serde_json::from_value(serde_json::json!({
                "role": "custom",
                "customType": "compaction_outcome",
                "content": "compacted",
                "display": true,
                "details": { "reason": "threshold", "outcome": "failed" },
                "timestamp": 6
            }))
            .unwrap();
        let unknown_row: pa_agent::types::AgentMessage =
            serde_json::from_value(serde_json::json!({ "role": "arbitrary", "payload": "x" }))
                .unwrap();
        let user = pa_agent::types::AgentMessage::user("keep");
        let converted = loop_convert_to_llm(vec![digest_row, user, outcome_row, unknown_row]);
        assert_eq!(converted.len(), 2);
        match &converted[0] {
            pa_agent::types::Message::User(user) => {
                // The digest row converts to a text-part array, not a
                // bare string.
                assert!(
                    matches!(&user.content, pa_agent::types::UserContent::Parts(parts)
                        if parts.iter().any(|part| matches!(part,
                            pa_agent::types::UserPart::Text(text)
                                if text.text.contains("[harness-digest]"))))
                );
                assert_eq!(user.timestamp, 5);
            }
            _ => panic!("expected user message"),
        }
        match &converted[1] {
            pa_agent::types::Message::User(user) => {
                assert!(
                    matches!(&user.content, pa_agent::types::UserContent::Text(text)
                        if text == "keep")
                );
            }
            _ => panic!("expected user message"),
        }
    }

    #[test]
    fn heartbeat_prompt_message_matches_the_ts_shape() {
        let job = AgentCronJob {
            id: "job-1".to_string(),
            status: crate::cron::JobStatus::Active,
            source: Some("rlm_heartbeat".to_string()),
            runtime_kind: None,
            delivery_mode: Some(crate::cron::DeliveryMode::Steer),
            active_session_id: "live-1".to_string(),
            session_id: "session-1".to_string(),
            session_file: "/w/session.jsonl".to_string(),
            cwd: "/w".to_string(),
            label: Some("mission".to_string()),
            prompt: "check the mission".to_string(),
            schedule: crate::cron::AgentCronSchedule {
                kind: crate::cron::ScheduleKind::Interval,
                expression: "every 10m".to_string(),
                interval_ms: Some(600_000),
            },
            created_at: "2026-09-22T00:00:00.000Z".to_string(),
            updated_at: "2026-09-22T00:00:00.000Z".to_string(),
            next_run_at: Some("2026-09-22T00:10:00.000Z".to_string()),
            last_run_at: None,
            last_skipped_at: None,
            last_error: None,
            run_count: 0,
        };
        let message = create_heartbeat_prompt_message(&job, 1_000);
        assert_eq!(message.custom_type, "heartbeat_prompt");
        assert!(message.display);
        assert_eq!(message.timestamp, 1_000);
        // The header sanitizes its schedule value.
        assert_eq!(
            message.content,
            UserContent::Text("[heartbeat: every 10m run#0]\n\ncheck the mission".to_string())
        );
        let details = message.details.unwrap();
        assert_eq!(details["jobId"], "job-1");
        assert_eq!(details["schedule"], "every 10m");
        assert_eq!(details["status"], "active");
        assert_eq!(details["runCount"], 0);
        assert_eq!(details["nextRunAt"], "2026-09-22T00:10:00.000Z");
        // An undefined lastRunAt is omitted, not null (TS JSON.stringify
        // drops undefined fields; a first fire carries no lastRunAt).
        assert!(details.get("lastRunAt").is_none());
        let delimited = crate::cron::AgentCronJob {
            schedule: crate::cron::AgentCronSchedule {
                kind: crate::cron::ScheduleKind::Cron,
                expression: "0 0,12:every[day]".to_string(),
                interval_ms: None,
            },
            ..job.clone()
        };
        let message = create_heartbeat_prompt_message(&delimited, 2_000);
        assert!(matches!(message.content, UserContent::Text(text)
                if text.starts_with("[heartbeat: 0 0 12 every day run#0]")));
        let repeat = crate::cron::AgentCronJob {
            last_run_at: Some("2026-09-22T00:10:00.000Z".to_string()),
            run_count: 1,
            ..job
        };
        let message = create_heartbeat_prompt_message(&repeat, 2_000);
        assert!(matches!(message.content, UserContent::Text(text)
                if text.starts_with("[heartbeat: every 10m run#1]")));
        let details = message.details.unwrap();
        assert_eq!(details["runCount"], 1);
        assert_eq!(details["lastRunAt"], "2026-09-22T00:10:00.000Z");
    }

    #[test]
    fn async_bash_completion_message_carries_the_output_tail() {
        let message = create_async_bash_completion_message(
            4321,
            "sleep 12; echo RW_WAKE_DONE",
            0,
            BackgroundOutputTail::Truncated("line 19\nRW_WAKE_DONE"),
            1_000,
        );
        assert_eq!(
            message,
            pa_types::session::CustomMessage {
                custom_type: "async_bash_completion".to_string(),
                content: UserContent::Text(
                    "[bash-done pid:4321 exit:0]\n\nCommand: \"sleep 12; echo RW_WAKE_DONE\"\n\n\
                     Output (truncated, newest lines only; `(job-status job)` with the job's id for the full output):\n\
                     ```\nline 19\nRW_WAKE_DONE\n```"
                        .to_string()
                ),
                display: true,
                details: Some(serde_json::json!({
                    "pid": 4321,
                    "command": "sleep 12; echo RW_WAKE_DONE",
                    "exitCode": 0,
                })),
                timestamp: 1_000,
                rest: serde_json::Map::default(),
            }
        );
        let message = create_async_bash_completion_message(
            11,
            "echo \"done\" && exit 2",
            2,
            BackgroundOutputTail::Complete(""),
            2_000,
        );
        assert_eq!(
            message.content,
            UserContent::Text(
                "[bash-done pid:11 exit:2]\n\nCommand: \"echo \\\"done\\\" && exit 2\"\n\nOutput: (none)"
                    .to_string()
            )
        );
    }

    #[test]
    fn async_cell_completion_message_carries_its_value_and_output_tail() {
        let message = create_async_cell_completion_message(
            "cell-7",
            CellEnd::Ok,
            "'finished'",
            BackgroundOutputTail::Truncated("step 19\nstep 20"),
            3_000,
        );
        assert_eq!(
            message,
            pa_types::session::CustomMessage {
                custom_type: "async_cell_completion".to_string(),
                content: UserContent::Text(
                    "[cell-done cell:cell-7 status:ok]\n\nValue:\n```\n'finished'\n```\n\n\
                     Output (truncated, newest lines only; `(job-status \"cell-7\")` for the full output):\n\
                     ```\nstep 19\nstep 20\n```"
                        .to_string()
                ),
                display: true,
                details: Some(serde_json::json!({ "cell": "cell-7", "status": "ok" })),
                timestamp: 3_000,
                rest: serde_json::Map::default(),
            }
        );
        let message = create_async_cell_completion_message(
            "cell-8",
            CellEnd::Interrupted,
            "Traceback (most recent call last):\nKeyboardInterrupt\n",
            BackgroundOutputTail::Complete(""),
            4_000,
        );
        assert_eq!(
            message.content,
            UserContent::Text(
                "[cell-done cell:cell-8 status:interrupted]\n\nError:\n```\nTraceback (most recent call last):\nKeyboardInterrupt\n```\n\nOutput: (none)"
                    .to_string()
            )
        );
    }

    #[test]
    fn bash_execution_becomes_user_text() {
        let bash = AgentMessage::BashExecution(pa_types::session::BashExecutionMessage {
            command: "cargo test".to_string(),
            output: "ok".to_string(),
            exit_code: Some(0),
            cancelled: false,
            truncated: false,
            full_output_path: None,
            timestamp: 0,
            exclude_from_context: None,
        });
        let converted = convert_to_llm(std::slice::from_ref(&bash));
        match &converted[0] {
            AgentMessage::User(user) => {
                assert!(user.content.text().starts_with("Ran `cargo test`"));
                assert!(user.content.text().contains("```"));
            }
            _ => panic!("expected user"),
        }
        let excluded = AgentMessage::BashExecution(pa_types::session::BashExecutionMessage {
            exclude_from_context: Some(true),
            command: "secret".to_string(),
            output: String::new(),
            exit_code: None,
            cancelled: false,
            truncated: false,
            full_output_path: None,
            timestamp: 0,
        });
        assert!(convert_to_llm(std::slice::from_ref(&excluded)).is_empty());
    }
}
