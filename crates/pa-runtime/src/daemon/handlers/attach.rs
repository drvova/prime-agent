//! The old daemon's attach, `get_state` and `get_messages` replies on the
//! runtime daemon, ported from its worker (`pa-daemon` `worker/connection.rs`
//! `handle_attach`, `worker/commands.rs` `handle_get_state` /
//! `handle_get_messages`, `worker/summary.rs`) so a client of the old wire
//! reads them unchanged (pa-tui's `wire2_compat` maps the commands here):
//!
//! - `session.snapshot {session, shape: "attach", clientId?, capabilities?,
//!   resumeCursor?}`: the attach result. `snapshot` holds the session's
//!   summary, its connection state, the messages window, `lastEventSequence`
//!   and `lastEventCursor` (the stream's generation and counter), and
//!   `children` (empty: the roster is its own feed); the top level repeats
//!   the cursor with `replay`, and, unless the client is `slim_attach`, the
//!   summary as `state` and the messages. A `windowed_snapshot` client gets
//!   the newest 512 display rows and, when older ones exist,
//!   `historyBeforeEntryId` (the window's first row) and `lastUserPromptMs`;
//!   any other client the context's messages. An `elide_snapshot_images`
//!   client gets image payloads elided. The transcript always comes in the
//!   reply: the chunked `session_snapshot_*` transfer is a client capability
//!   (`chunked_snapshot`) this reply does not offer, as the old worker's own
//!   reply did not.
//! - `session.snapshot {session, shape: "state"}`: the summary (`get_state`).
//! - `session.snapshot {session, shape: "connection"}`: the connection state
//!   (`get_connection_state`): the session's file and directory, its queue modes,
//!   service tier, scoped models and the rest the client's commands read.
//! - `transcript.page {session, shape: "messages", page?, historyLeafId?,
//!   capabilities?}`: without `page`, the context's messages; with one (the
//!   old `TranscriptPage`, an end or a start page), the display rows it
//!   names with `firstEntryId`, `lastEntryId`, `more` and `historyLeafId`.
//!   An anchor or a `historyLeafId` off the active branch is the old
//!   refusal, "History branch changed".
//!
//! An open session's rows are the ones its engine's session manager holds,
//! which are the transcript as stored (it opened them from the store and
//! writes each row there as it appends it), so the stored copy is not read
//! and parsed again; a saved session's are read from the store. The active
//! branch runs from the session's leaf, and a read never waits on a running
//! turn. What the old
//! summary took from its worker process is the daemon's here: `workerPid` is
//! the daemon's pid (sessions run in it) and `workerState` is `ready`; a
//! worker instance id, a model fallback notice and a roster-delta counter
//! have no counterpart (`rosterDeltaSequence` is 0, the others are absent).

use std::borrow::Cow;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::UNIX_EPOCH;

use anyhow::Context as _;
use pa_core::session::display_transcript::{
    compaction_summary_message, continues_run, custom_message_row, elide_image_payloads,
    prompt_timestamp_ms, settle_cut, DisplayRow,
};
use pa_core::session::store::{store, TranscriptGeneration};
use pa_core::settings::QueueModeSetting;
use pa_types::daemon::{DaemonResumeCursor, TranscriptPage};
use pa_types::session::FileEntry;
use serde_json::{json, Map, Value};

use super::composition::{Composition, Need};
use super::{transcript_entries, RuntimeHandlers};
use crate::session::{LiveEngine, SessionBuilder};

/// The display rows a windowed attach carries (the old worker's
/// `ATTACH_TAIL_MESSAGE_BUDGET`).
const ATTACH_TAIL_MESSAGE_BUDGET: usize = 512;

/// The old refusal of a page whose anchor left the active branch.
const BRANCH_CHANGED: &str = "History branch changed";

/// One stored row of the active branch: its kind, id, time, and the rest of
/// its members.
struct BranchRow {
    kind: String,
    id: String,
    timestamp: String,
    fields: Value,
}

impl BranchRow {
    /// The stored row `entry` (not a header) as a branch row.
    fn of(entry: &FileEntry) -> anyhow::Result<Self> {
        let mut fields = serde_json::to_value(entry)?;
        let member = |key: &str| fields[key].as_str().unwrap_or_default().to_string();
        let (kind, id, timestamp) = (member("type"), member("id"), member("timestamp"));
        if let Some(object) = fields.as_object_mut() {
            for key in ["type", "id", "parentId", "timestamp"] {
                object.remove(key);
            }
        }
        Ok(BranchRow {
            kind,
            id,
            timestamp,
            fields,
        })
    }

    /// The row's wire message, when it carries one (a `custom_message` row
    /// as `role: "custom"`).
    fn message(&self) -> Option<Cow<'_, Value>> {
        match self.kind.as_str() {
            "message" => self.fields.get("message").map(Cow::Borrowed),
            "custom_message" => Some(Cow::Owned(custom_message_row(
                &self.fields,
                &self.timestamp,
            ))),
            _ => None,
        }
    }

    /// The compaction row's summary message.
    fn summary(&self, retained_count: Option<usize>) -> Value {
        compaction_summary_message(&self.fields, iso_ms(&self.timestamp), retained_count)
    }

    /// The row as a display-transcript row: a message-bearing row, or a
    /// compaction as its summary in place.
    fn display(&self) -> Option<DisplayRow<'_>> {
        let message = if self.kind == "compaction" {
            Cow::Owned(self.summary(None))
        } else {
            self.message()?
        };
        Some((self.id.as_str(), message))
    }
}

/// An ISO time's epoch milliseconds (0 when it is none).
fn iso_ms(iso: &str) -> u64 {
    pa_types::incident::timestamp_to_ms(iso)
        .and_then(|ms| u64::try_from(ms).ok())
        .unwrap_or(0)
}

/// The last transcript a read built, kept while the store's generation of it
/// and the leaf it was read through stand. A saved session's pages read the
/// same transcript one after another, and each would otherwise read and
/// parse it whole; an open session's are its engine's
/// ([`Transcript::of_open`]).
#[derive(Default)]
pub(super) struct TranscriptCache(Mutex<Option<CachedTranscript>>);

struct CachedTranscript {
    path: PathBuf,
    generation: TranscriptGeneration,
    leaf: Option<String>,
    transcript: Arc<Transcript>,
}

impl TranscriptCache {
    /// [`Transcript::read`] of `path` through `leaf`, the kept one while the
    /// transcript is the generation it was read at. The generation is taken
    /// before the read: a row appended meanwhile is read again next time.
    pub(super) fn read(
        &self,
        path: &Path,
        open: bool,
        leaf: Option<String>,
    ) -> anyhow::Result<Arc<Transcript>> {
        let generation = if store().exists(path) {
            Some(store().stat(path)?.generation)
        } else {
            None
        };
        if let Some(generation) = generation {
            if let Some(kept) = crate::lock(&self.0).as_ref().filter(|kept| {
                kept.path == path && kept.generation == generation && kept.leaf == leaf
            }) {
                return Ok(Arc::clone(&kept.transcript));
            }
        }
        let transcript = Arc::new(Transcript::read(path, open, leaf.clone())?);
        if let Some(generation) = generation {
            *crate::lock(&self.0) = Some(CachedTranscript {
                path: path.to_path_buf(),
                generation,
                leaf,
                transcript: Arc::clone(&transcript),
            });
        }
        Ok(transcript)
    }
}

/// What an open session's engine holds of its transcript, taken at once on
/// its runtime: the session's leaf and, when its session manager holds the
/// transcript at `path` as stored (a persisted manager of that file), its
/// entries.
struct HeldTranscript {
    leaf: Option<String>,
    entries: Option<Vec<FileEntry>>,
}

impl HeldTranscript {
    /// Takes what `live`'s session manager holds of the transcript at
    /// `path`, under its lock (a clone: the rows are built off the
    /// session's runtime).
    async fn take(live: &LiveEngine, path: &Path) -> anyhow::Result<Self> {
        let (engine, path) = (Arc::clone(&live.engine), path.to_path_buf());
        live.runtime
            .spawn(async move {
                let persistence = engine.session.shared_persistence();
                let manager = persistence.lock().await;
                HeldTranscript {
                    leaf: manager.get_leaf_id().map(str::to_string),
                    entries: (manager.is_persisted()
                        && manager.get_session_file() == Some(path.as_path()))
                    .then(|| manager.get_all_entries().to_vec()),
                }
            })
            .await
            .context("the session's runtime ended during the read")
    }
}

/// What the attach reads of the session's transcript: what its rows as
/// stored count, and the active branch through `leaf`.
pub(super) struct Transcript {
    /// The transcript's `message` rows (the old store's `message_count`).
    message_count: usize,
    /// The text of its first user message that has one (the old summary's
    /// `firstMessage`).
    first_message: Option<String>,
    /// The newest timestamp among [`Self::context_messages`].
    last_context_ms: Option<u64>,
    /// The active branch's rows, root first; none for a transcript built for
    /// a summary ([`Need::Summary`]), which reads only what it counts.
    branch: Vec<BranchRow>,
    leaf: Option<String>,
}

/// The stored row kinds a [`Transcript`] tells apart before it builds a
/// row: the header, the conversation messages and the compactions.
#[derive(Clone, Copy)]
enum StoredKind {
    Session,
    Message,
    Compaction,
}

/// Whether `entry` is stored as a row of `kind` (its `type`): its variant's,
/// or an unmodelled row's own `type`, as the stored row serializes.
fn stored_as(entry: &FileEntry, kind: StoredKind) -> bool {
    match entry {
        FileEntry::Header { .. } => matches!(kind, StoredKind::Session),
        FileEntry::Message { .. } => matches!(kind, StoredKind::Message),
        FileEntry::Compaction { .. } => matches!(kind, StoredKind::Compaction),
        FileEntry::Unknown { rest } => {
            let name = match kind {
                StoredKind::Session => "session",
                StoredKind::Message => "message",
                StoredKind::Compaction => "compaction",
            };
            rest.get("type").and_then(Value::as_str) == Some(name)
        }
        FileEntry::ToolStarted { .. }
        | FileEntry::ToolProgress { .. }
        | FileEntry::ThinkingLevelChange { .. }
        | FileEntry::ServiceTierChange { .. }
        | FileEntry::ModelChange { .. }
        | FileEntry::BranchSummary { .. }
        | FileEntry::Custom { .. }
        | FileEntry::ChildUsageAttributed { .. }
        | FileEntry::Label { .. }
        | FileEntry::SessionInfo { .. }
        | FileEntry::SessionState { .. }
        | FileEntry::GitState { .. }
        | FileEntry::CustomMessage { .. } => false,
    }
}

/// Where `branch`'s conversation lies: the latest compaction's index with
/// the rows it retains (from its `firstKeptEntryId`, else none), then the
/// rows appended after it; without a compaction, the whole branch. The cut
/// can name bookkeeping, not just a message row.
fn context_split<T>(
    branch: &[T],
    is_compaction: impl Fn(&T) -> bool,
    id: impl Fn(&T) -> &str,
    first_kept: impl Fn(&T) -> &str,
) -> (
    Option<(usize, std::ops::Range<usize>)>,
    std::ops::Range<usize>,
) {
    let Some(at) = branch.iter().rposition(&is_compaction) else {
        return (None, 0..branch.len());
    };
    let first_kept = first_kept(&branch[at]);
    let kept_from = branch[..at]
        .iter()
        .position(|row| id(row) == first_kept)
        .unwrap_or(at);
    (Some((at, kept_from..at)), at + 1..branch.len())
}

/// The newest timestamp among the conversation messages of the branch
/// `walked` (root first; the attach's `context_messages`), building only the
/// rows it reads, from the newest back.
fn last_context_timestamp_ms(walked: &[&FileEntry]) -> anyhow::Result<Option<u64>> {
    let timestamp = |entry: &FileEntry| -> anyhow::Result<Option<u64>> {
        Ok(BranchRow::of(entry)?
            .message()
            .and_then(|message| message["timestamp"].as_u64()))
    };
    let (compaction, after) = context_split(
        walked,
        |entry| stored_as(entry, StoredKind::Compaction),
        |entry| entry.id().unwrap_or_default(),
        |entry| match entry {
            FileEntry::Compaction { payload, .. } => payload.first_kept_entry_id.as_str(),
            FileEntry::Unknown { rest } => rest
                .get("firstKeptEntryId")
                .and_then(Value::as_str)
                .unwrap_or_default(),
            FileEntry::Header { .. }
            | FileEntry::Message { .. }
            | FileEntry::ToolStarted { .. }
            | FileEntry::ToolProgress { .. }
            | FileEntry::ThinkingLevelChange { .. }
            | FileEntry::ServiceTierChange { .. }
            | FileEntry::ModelChange { .. }
            | FileEntry::BranchSummary { .. }
            | FileEntry::Custom { .. }
            | FileEntry::ChildUsageAttributed { .. }
            | FileEntry::Label { .. }
            | FileEntry::SessionInfo { .. }
            | FileEntry::SessionState { .. }
            | FileEntry::GitState { .. }
            | FileEntry::CustomMessage { .. } => "",
        },
    );
    for entry in walked[after].iter().rev() {
        if let Some(ms) = timestamp(entry)? {
            return Ok(Some(ms));
        }
    }
    let Some((at, kept)) = compaction else {
        return Ok(None);
    };
    for entry in walked[kept].iter().rev() {
        if let Some(ms) = timestamp(entry)? {
            return Ok(Some(ms));
        }
    }
    Ok(BranchRow::of(walked[at])?.summary(None)["timestamp"].as_u64())
}

impl Transcript {
    /// Reads the transcript at `path`; the branch runs back from `leaf`
    /// (the session's own leaf; the last row's when it has none).
    pub(super) fn read(
        path: &std::path::Path,
        open: bool,
        leaf: Option<String>,
    ) -> anyhow::Result<Self> {
        Self::of_entries(&transcript_entries(path, open)?, leaf, Need::Whole)
    }

    /// The transcript an open session's engine holds of `path`, read off it
    /// as [`HeldTranscript`] took it: the rows the store holds are the
    /// entries the engine's session manager holds (it opened them from the
    /// store and writes every row it appends there as it appends it), so the
    /// stored copy is not read and parsed again. A transcript the store
    /// does not hold yet has no rows, as its read has none; one the manager
    /// does not hold as stored (another file, or none) is read.
    fn of_open(
        cache: &TranscriptCache,
        path: &Path,
        held: HeldTranscript,
        need: Need,
    ) -> anyhow::Result<Arc<Self>> {
        match held.entries {
            Some(entries) if store().exists(path) => {
                Self::of_entries(&entries, held.leaf, need).map(Arc::new)
            }
            _ => cache.read(path, true, held.leaf),
        }
    }

    /// The transcript of the stored rows `entries` (the header first), its
    /// branch run back from `leaf`: only the rows it reads are built as their
    /// stored form (for [`Need::Summary`], the few its times read).
    fn of_entries(entries: &[FileEntry], leaf: Option<String>, need: Need) -> anyhow::Result<Self> {
        let leaf = leaf.or_else(|| {
            entries
                .last()
                .filter(|entry| !stored_as(entry, StoredKind::Session))
                .and_then(FileEntry::id)
                .map(str::to_string)
        });
        let by_id: std::collections::HashMap<&str, &FileEntry> = entries
            .iter()
            .filter_map(|entry| Some((entry.id()?, entry)))
            .collect();
        let mut walked = Vec::new();
        let mut next = leaf.as_deref().and_then(|id| by_id.get(id).copied());
        while let Some(entry) = next {
            if stored_as(entry, StoredKind::Session) {
                break;
            }
            walked.push(entry);
            // A cycle in a damaged transcript ends the walk.
            if walked.len() > entries.len() {
                break;
            }
            next = entry.parent_id().and_then(|id| by_id.get(id).copied());
        }
        walked.reverse();
        let last_context_ms = last_context_timestamp_ms(&walked)?;
        let branch = match need {
            Need::Whole => walked
                .into_iter()
                .map(BranchRow::of)
                .collect::<anyhow::Result<_>>()?,
            Need::Summary => Vec::new(),
        };
        let messages = entries
            .iter()
            .filter(|entry| stored_as(entry, StoredKind::Message));
        // Read in order up to the first user message with text (the first
        // row after the header, in nearly every session).
        let mut first_message = None;
        for entry in messages.clone() {
            let row = serde_json::to_value(entry)?;
            let text = message_text(&row["message"]);
            if row["message"]["role"] == "user" && !text.is_empty() {
                first_message = Some(text);
                break;
            }
        }
        Ok(Transcript {
            message_count: messages.count(),
            first_message,
            last_context_ms,
            branch,
            leaf,
        })
    }

    /// The branch's conversation, compacted view first (the old store's
    /// `messages`): a `compactionSummary` message with the retained count,
    /// the retained messages from `firstKeptEntryId`, then everything
    /// appended after; without a compaction, the plain message list.
    pub(super) fn context_messages(&self) -> Vec<Value> {
        let (compaction, after) = self.context_rows();
        let mut messages = Vec::new();
        if let Some((compaction, kept)) = compaction {
            let kept: Vec<Value> = kept
                .iter()
                .filter_map(|row| row.message().map(Cow::into_owned))
                .collect();
            messages.push(compaction.summary(Some(kept.len())));
            messages.extend(kept);
        }
        messages.extend(
            after
                .iter()
                .filter_map(|row| row.message().map(Cow::into_owned)),
        );
        messages
    }

    /// The branch's rows that make its conversation: the latest compaction
    /// with the rows it retains (from `firstKeptEntryId`), then the rows
    /// appended after it; without a compaction, the whole branch.
    fn context_rows(&self) -> (Option<(&BranchRow, &[BranchRow])>, &[BranchRow]) {
        let (compaction, after) = context_split(
            &self.branch,
            |row| row.kind == "compaction",
            |row| row.id.as_str(),
            |row| row.fields["firstKeptEntryId"].as_str().unwrap_or_default(),
        );
        (
            compaction.map(|(at, kept)| (&self.branch[at], &self.branch[kept])),
            &self.branch[after],
        )
    }

    /// The newest user prompt's time on the branch (the attach's resume
    /// marker).
    fn last_user_prompt_ms(&self) -> Option<u64> {
        self.branch
            .iter()
            .rev()
            .filter(|row| row.kind == "message")
            .find_map(|row| row.fields.get("message").filter(|m| m["role"] == "user"))
            .and_then(prompt_timestamp_ms)
    }
}

/// One page of the display transcript (the old store's `transcript_page`):
/// its messages, first and last row ids and whether rows lie past its far
/// side; `None` when an anchor is not a display row on the branch.
fn page(
    display: &[DisplayRow<'_>],
    page: &TranscriptPage,
) -> Option<(Vec<Value>, Value, Value, bool)> {
    let anchor = |id: &Option<String>| -> Option<Option<usize>> {
        match id {
            None => Some(None),
            Some(id) => display.iter().position(|(row, _)| row == id).map(Some),
        }
    };
    let (range, more) = match page {
        TranscriptPage::End { before, limit } => end_page(display, anchor(before)?, *limit),
        TranscriptPage::Start {
            after,
            until,
            limit,
        } => start_page(display, anchor(after)?, anchor(until)?, *limit),
    };
    let rows = &display[range];
    Some((
        rows.iter()
            .map(|(_, message)| message.clone().into_owned())
            .collect(),
        rows.first().map_or(Value::Null, |(id, _)| json!(id)),
        rows.last().map_or(Value::Null, |(id, _)| json!(id)),
        more,
    ))
}

/// The newest `limit` rows before the `before` row (the tail without it),
/// cut where no tool call is split from its result.
fn end_page(
    display: &[DisplayRow<'_>],
    before: Option<usize>,
    limit: usize,
) -> (std::ops::Range<usize>, bool) {
    let end = before.unwrap_or(display.len());
    // The page, then the run that moves its cut back, then the rows the
    // cut's tool calls may pair with.
    let mut low = end.saturating_sub(limit);
    while low > 0 && low < end && continues_run(&display[low].1) {
        low -= 1;
    }
    let cut_row = low;
    let low = low.saturating_sub(limit);
    let slice = &display[low..before.map_or(end, |before| before + 1)];
    let start = settle_cut(slice, cut_row - low);
    ((low + start).min(end)..end, low + start > 0)
}

/// The oldest `limit` rows after the `after` row (the head without it),
/// stopping before the `until` row, cut where no tool call is split from
/// its result.
fn start_page(
    display: &[DisplayRow<'_>],
    after: Option<usize>,
    until: Option<usize>,
    limit: usize,
) -> (std::ops::Range<usize>, bool) {
    let first = after.map_or(0, |after| after + 1);
    let Some(last) = until.or_else(|| display.len().checked_sub(1)) else {
        return (0..0, false);
    };
    let through = (last + 1).max(first);
    let taken = (through - first).min(limit.saturating_mul(2).saturating_add(1));
    let reached_until = taken > 0 && until == Some(first + taken - 1);
    let available = taken - usize::from(reached_until);
    if available <= limit {
        return (first..first + available, false);
    }
    if limit == 0 {
        return (first..first, true);
    }
    // The `limit` rows before the page, for calls whose results the cut
    // would split.
    let low = after.map_or(first, |after| (after + 1).saturating_sub(limit));
    let slice = &display[low..first + taken];
    let cut = settle_cut(slice, first - low + limit);
    if cut > first - low {
        return (first..low + cut, true);
    }
    // The cut fell back to the page start: the page runs to the `until` row.
    (first..through - usize::from(until.is_some()), false)
}

/// A client's capability list from `args[key]` (strings only).
fn string_list(args: &Value, key: &str) -> Option<Vec<String>> {
    args.get(key).and_then(Value::as_array).map(|items| {
        items
            .iter()
            .filter_map(Value::as_str)
            .map(str::to_string)
            .collect()
    })
}

/// The wire name of a queue mode setting.
fn queue_mode(mode: QueueModeSetting) -> &'static str {
    match mode {
        QueueModeSetting::All => "all",
        QueueModeSetting::OneAtATime => "one-at-a-time",
    }
}

/// A message's text: its text blocks joined with spaces (the old summary's
/// `firstMessage`).
fn message_text(message: &Value) -> String {
    match &message["content"] {
        Value::String(text) => text.clone(),
        Value::Array(blocks) => blocks
            .iter()
            .filter(|block| block["type"] == "text")
            .filter_map(|block| block["text"].as_str())
            .collect::<Vec<_>>()
            .join(" "),
        _ => String::new(),
    }
}

/// What the attach reads from an open session's engine, on its runtime.
struct EngineState {
    model: pa_agent::types::Model,
    thinking_level: Value,
    streaming: bool,
    running_tools: bool,
    session_file: Option<PathBuf>,
    session_name: Option<String>,
    session_dir: PathBuf,
    cwd: PathBuf,
    header: Option<pa_types::session::SessionHeader>,
    warning_shown: bool,
    tool_calls: u64,
    /// What only the connection state reads ([`Need::Whole`]).
    whole: Option<WholeEngineState>,
}

/// What the attach reads from an open session's engine for its connection
/// state only.
struct WholeEngineState {
    service_tier: Option<pa_types::ai::ServiceTier>,
    todos: pa_types::todo::TodoList,
    compactions: usize,
    auto_compaction: bool,
    goal: Value,
    context_usage: Option<pa_types::usage::ContextUsage>,
}

/// The old summary and connection state of one open session.
pub(super) struct Composed {
    pub(super) summary: Value,
    /// The connection state, composed for a read that needs it
    /// ([`Need::Whole`]).
    state: Option<Value>,
    transcript: Arc<Transcript>,
}

impl Composition for Composed {
    fn serves(&self, need: Need) -> bool {
        match need {
            Need::Summary => true,
            Need::Whole => self.state.is_some(),
        }
    }
}

impl Composed {
    /// The connection state of a [`Need::Whole`] composition.
    fn state(&self) -> anyhow::Result<&Value> {
        self.state
            .as_ref()
            .context("the session's connection state was not composed")
    }
}

impl<B: SessionBuilder> RuntimeHandlers<B> {
    /// `session.snapshot` with a `shape` (see the module documentation).
    pub(super) async fn shaped_snapshot(&self, args: &Value, shape: &str) -> anyhow::Result<Value> {
        match shape {
            "attach" => self.attach_snapshot(args).await,
            "state" => Ok(self.compose(args, Need::Summary).await?.summary.clone()),
            "connection" => Ok(self.compose(args, Need::Whole).await?.state()?.clone()),
            other => {
                anyhow::bail!("session.snapshot has no shape {other:?} (attach, state, connection)")
            }
        }
    }

    /// Reads open session `args.session`'s engine and transcript into the
    /// old summary and, for [`Need::Whole`], its connection state.
    async fn compose(&self, args: &Value, need: Need) -> anyhow::Result<Arc<Composed>> {
        let id = self.attached_session(args)?;
        self.compose_session(&id, need).await
    }

    /// [`Self::compose`] of session `id`: an open session, or a subagent
    /// below one, whose summary also names its parent and its handle
    /// (`runtimeKind: "subagent"`, the old child worker's). A read reuses
    /// the composition of a read that began after it arrived
    /// (`handlers/composition.rs`): the roster's composer and the attach of a
    /// session being opened are served one.
    #[expect(
        clippy::too_many_lines,
        reason = "the summary and the state are composed key by key in the old wire's order"
    )]
    pub(super) async fn compose_session(
        &self,
        id: &str,
        need: Need,
    ) -> anyhow::Result<Arc<Composed>> {
        let id = id.to_string();
        let mut turn = self.compositions.turn(&id, need).await;
        if let Some(composed) = turn.reused() {
            return Ok(composed);
        }
        // Where the session's transcript is: answered again once the
        // composition begins reading (a replacement moves it).
        let locate = || -> anyhow::Result<(Option<crate::subagents::Lineage>, PathBuf)> {
            let lineage = self.runtime.subagents().lineage(&id);
            let path = match (self.open.path(&id), &lineage) {
                (Some(path), _) => path,
                (None, Some(lineage)) => lineage
                    .session_file
                    .as_ref()
                    .map(PathBuf::from)
                    .with_context(|| format!("subagent {id} has no transcript"))?,
                (None, None) => anyhow::bail!("session {id} is not open in the runtime daemon"),
            };
            Ok((lineage, path))
        };
        locate()?;
        let live = self.runtime.built_engine(&id).await?;
        // Everything from here on is read after every read this composition
        // serves arrived.
        let need = turn.begin();
        let whole = need == Need::Whole;
        let (lineage, path) = locate()?;
        let engine = std::sync::Arc::clone(&live.engine);
        let read = live
            .runtime
            .spawn(async move {
                let agent = engine.session.agent();
                let agent_state = agent.state().await;
                let persistence = engine.session.shared_persistence();
                let manager = persistence.lock().await;
                let warning_shown = manager.anthropic_warning_shown();
                let state_only = whole.then(|| WholeEngineState {
                    service_tier: manager.active_context().service_tier,
                    todos: manager.active_todo_list().unwrap_or_default(),
                    compactions: manager
                        .get_all_entries()
                        .iter()
                        .filter(|entry| {
                            matches!(entry, pa_types::session::FileEntry::Compaction { .. })
                        })
                        .count(),
                    auto_compaction: engine.session.auto_compaction_enabled(),
                    goal: Value::Null,
                    context_usage: pa_core::session_engine::wire_events::settled_context_usage(
                        &agent_state.messages,
                        agent_state.model.context_window,
                    ),
                });
                let state = EngineState {
                    thinking_level: serde_json::to_value(agent_state.thinking_level)
                        .unwrap_or(json!("off")),
                    streaming: agent_state.is_streaming,
                    running_tools: agent_state.is_streaming
                        && !agent_state.pending_tool_calls.is_empty(),
                    model: agent_state.model,
                    session_file: manager.get_session_file().map(std::path::Path::to_path_buf),
                    session_name: manager.get_session_name(),
                    session_dir: manager.get_session_dir().to_path_buf(),
                    cwd: manager.get_cwd().to_path_buf(),
                    header: manager.get_header().cloned(),
                    warning_shown,
                    tool_calls: crate::subagents::branch_tool_calls(&manager),
                    whole: None,
                };
                drop(manager);
                let Some(state_only) = state_only else {
                    return state;
                };
                // The goal driver after the persistence guard: goal changes
                // take the driver first.
                let goal = serde_json::to_value(
                    engine
                        .goal_driver
                        .lock()
                        .await
                        .state_with_creation_elapsed(),
                )
                .unwrap_or(Value::Null);
                EngineState {
                    whole: Some(WholeEngineState { goal, ..state_only }),
                    ..state
                }
            })
            .await
            .context("the session's runtime ended during the read")?;
        let model = self.full_model(&read.model).await?;
        let model_metadata = json!({
            "id": model.id,
            "name": model.name,
            "api": model.api,
            "provider": model.provider,
            "reasoning": model.reasoning,
        });
        let ((_, _), actions) = self
            .runtime
            .stream_view(&id)
            .context("the session closed")?;
        let lane = self.runtime.lane(&id);
        let compacting = lane
            .running
            .as_ref()
            .is_some_and(|task| task.prompt.trim_start().starts_with("/compact"));
        let bash_running = self.open.bashes.running(&id);
        let subagents_running = self
            .runtime
            .subagents()
            .roster(&id)
            .await
            .iter()
            .any(|child| child["status"] == "running");
        let queued = actions["queuedCount"].as_u64().unwrap_or_default();
        let attached = self.attached.clients_of(&id);
        // The transcript is the engine's, taken as the read of the stored
        // copy it stands for was (last, so that the rows are no older than
        // they were). The usage is the catalog's own-usage fold of the
        // transcript (the old worker's summary read the same fold), with its
        // billing split.
        let held = HeldTranscript::take(&live, &path).await?;
        let (transcript, usage) = {
            let path = path.clone();
            let transcripts = Arc::clone(&self.transcripts);
            tokio::task::spawn_blocking(move || {
                let usage =
                    pa_core::session::catalog::read_session_info(&path).and_then(|info| info.usage);
                Transcript::of_open(&transcripts, &path, held, need)
                    .map(|transcript| (transcript, usage))
            })
            .await
            .context("the transcript's thread panicked")??
        };
        let created = read.header.as_ref().map(|header| header.timestamp.clone());
        // The transcript's time; before its first row is stored, the
        // session's creation (the old worker wrote its file's header at
        // create, so its `modified` was that time until the first turn).
        let modified = store()
            .stat(&path)
            .ok()
            .and_then(|stat| stat.modified)
            .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
            .and_then(|since| i64::try_from(since.as_millis()).ok())
            .map(pa_core::session::manager::format_iso)
            .or_else(|| created.clone());
        let last_activity_at = transcript
            .last_context_ms
            .and_then(|ms| i64::try_from(ms).ok())
            .map(pa_core::session::manager::format_iso)
            .or_else(|| modified.clone())
            .or_else(|| created.clone());
        let first_message = transcript.first_message.clone();
        let message_count = transcript.message_count;
        let session_file = read.session_file.as_ref().map_or_else(
            || path.display().to_string(),
            |file| file.display().to_string(),
        );
        let cwd = read.cwd.display().to_string();
        let mut summary = Map::new();
        let mut put = |key: &str, value: Value| {
            summary.insert(key.to_string(), value);
        };
        put("id", json!(id));
        put(
            "lifecycle",
            json!(if message_count > 0 || read.streaming {
                "live"
            } else {
                "draft"
            }),
        );
        put(
            "activity",
            json!(if read.streaming || compacting || subagents_running {
                "working"
            } else {
                "idle"
            }),
        );
        put(
            "isSessionActive",
            json!(read.streaming || compacting || queued > 0),
        );
        put("hasRegisteredCronJob", json!(false));
        if let Some(at) = &last_activity_at {
            put("lastActivityAt", json!(at));
        }
        put(
            "rlmDepth",
            json!(lineage.as_ref().map_or_else(
                || read
                    .header
                    .as_ref()
                    .and_then(|header| header.rlm_depth)
                    .unwrap_or(0),
                |lineage| u64::from(lineage.depth)
            )),
        );
        put("activeSessionId", json!(id));
        put("sessionId", json!(id));
        put("sessionFile", json!(session_file));
        if let Some(name) = &read.session_name {
            put("sessionName", json!(name));
        }
        put("cwd", json!(cwd));
        put("thinkingLevel", read.thinking_level.clone());
        put("isStreaming", json!(read.streaming));
        put("isCompacting", json!(compacting));
        put("isBashRunning", json!(bash_running));
        put("isRunningTools", json!(read.running_tools));
        put("hasRunningSubagents", json!(subagents_running));
        put("attachedClients", json!(attached));
        put("messageCount", json!(message_count));
        put("sessionActions", actions.clone());
        if let Some(created) = &created {
            put("created", json!(created));
        }
        if let Some(modified) = &modified {
            put("modified", json!(modified));
        }
        if let Some(first) = &first_message {
            put("firstMessage", json!(first));
        }
        // The family member its newest named `agent_message.wait` waits on,
        // the edge a cycle walk follows (the old summary's).
        if let Some(target) = self.runtime.subagents().waiting_on(&id) {
            put("waitingOn", json!(target));
        }
        if read.tool_calls > 0 {
            put("toolUseCount", json!(read.tool_calls));
        }
        // A root opened from a subagent's transcript keeps the parent its
        // header names, as the old worker's summary did, so a client nests it
        // under that parent.
        let header_parent = read
            .header
            .as_ref()
            .and_then(|header| header.parent_session.clone());
        if let (None, Some(parent)) = (&lineage, &header_parent) {
            put("parentSessionPath", json!(parent));
        }
        if let Some(lineage) = &lineage {
            put("parentSessionPath", json!(lineage.parent_file));
            put("parentActiveSessionId", json!(lineage.parent_id));
            put("parentSessionId", json!(lineage.parent_id));
            put("rlmChildId", json!(lineage.child_id));
        }
        if let Some(usage) = &usage {
            put("usage", json!(usage));
        }
        put("workerState", json!("ready"));
        put("workerPid", json!(std::process::id()));
        put("rosterDeltaSequence", json!(0));
        put("model", model_metadata.clone());
        // Why it does not run on the model it was meant to, as the old
        // worker's summary says: its saved model not restored, else the
        // saved default it could not start on.
        if let Some(message) = live
            .model_fallback_message
            .clone()
            .or_else(|| self.open.model_fallback_message(&id))
        {
            put("modelFallbackMessage", json!(message));
        }
        put(
            "runtimeKind",
            json!(if lineage.is_some() {
                "subagent"
            } else {
                "top-level"
            }),
        );
        put("unfinishedActionCount", json!(0));
        put("anthropicWarningShown", json!(read.warning_shown));
        let summary = Value::Object(summary);
        // The connection state, for a read that needs it.
        let state = match read.whole {
            None => None,
            Some(whole) => {
                // The modes the session's next turn takes from the settings, as a
                // runtime daemon's session does at each turn's start.
                let (steering_mode, follow_up_mode) = {
                    let (cwd, agent_dir) = (read.cwd.clone(), self.agent_dir.clone());
                    tokio::task::spawn_blocking(move || {
                        let settings = pa_core::settings::SettingsManager::create(&cwd, &agent_dir);
                        (settings.get_steering_mode(), settings.get_follow_up_mode())
                    })
                    .await
                    .context("the settings' thread panicked")?
                };
                let levels: Vec<&str> = pa_types::ai::get_supported_thinking_levels(&model)
                    .into_iter()
                    .map(pa_types::ai::ModelThinkingLevel::wire_name)
                    .collect();
                let tier = pa_types::ai::clamp_service_tier(Some(&model), whole.service_tier)
                    .unwrap_or(pa_types::ai::ServiceTier::Auto);
                let mut state = json!({
                    "activeSessionId": id,
                    "cwd": cwd,
                    "model": model_metadata,
                    "thinkingLevel": read.thinking_level,
                    "serviceTier": tier,
                    "availableThinkingLevels": levels,
                    "isStreaming": read.streaming,
                    "isCompacting": compacting,
                    "isBashRunning": bash_running,
                    "retryAttempt": 0,
                    "steeringMode": queue_mode(steering_mode),
                    "followUpMode": queue_mode(follow_up_mode),
                    "sessionFile": session_file,
                    "sessionId": id,
                });
                if let Some(name) = &read.session_name {
                    state["sessionName"] = json!(name);
                }
                state["sessionDir"] = json!(read.session_dir.display().to_string());
                state["leafId"] = json!(transcript.leaf);
                state["autoCompactionEnabled"] = json!(whole.auto_compaction);
                state["messageCount"] = json!(message_count);
                state["sessionActions"] = actions;
                state["compactionCount"] = json!(whole.compactions);
                state["goal"] = whole.goal;
                state["todos"] = serde_json::to_value(&whole.todos)?;
                // The kernel question waiting for a reply, for a client that
                // attaches while it waits.
                if let Some(question) = self
                    .runtime
                    .subagents()
                    .interaction(&id)
                    .and_then(|interaction| interaction.open_question())
                {
                    state["pendingQuestion"] = serde_json::to_value(question)?;
                }
                state["scopedModels"] = json!(self.open.scoped_models(&id));
                state["activeToolNames"] = json!([]);
                if let Some(usage) = whole.context_usage {
                    state["contextUsage"] = serde_json::to_value(usage)?;
                }
                Some(state)
            }
        };
        let composed = Arc::new(Composed {
            summary,
            state,
            transcript,
        });
        turn.serve(&composed);
        Ok(composed)
    }

    /// `session.snapshot {shape: "attach"}`: the old attach result.
    #[expect(
        clippy::too_many_lines,
        reason = "the attach result is built key by key in the old wire's order"
    )]
    async fn attach_snapshot(&self, args: &Value) -> anyhow::Result<Value> {
        let client_id = args
            .get("clientId")
            .and_then(Value::as_str)
            .unwrap_or("anonymous")
            .to_string();
        // The old wire's capability set: the supported ones, or its default
        // pair when the client names none.
        let supported = [
            "attach_snapshot",
            "event_sequence",
            "slim_attach",
            "chunked_snapshot",
            "client_owned_sessions",
            "elide_snapshot_images",
            "windowed_snapshot",
            pa_types::daemon::message_delta::MESSAGE_UPDATE_DELTA_CAPABILITY,
            pa_types::question::QUESTIONS_CAPABILITY,
        ];
        let capabilities: Vec<String> = string_list(args, "capabilities").map_or_else(
            || vec!["attach_snapshot".to_string(), "event_sequence".to_string()],
            |named| {
                named
                    .into_iter()
                    .filter(|capability| supported.contains(&capability.as_str()))
                    .collect()
            },
        );
        // A routed attach carries the client's own set as
        // `clientCapabilities`: the window and the elision follow it.
        let client_capabilities =
            string_list(args, "clientCapabilities").unwrap_or_else(|| capabilities.clone());
        let has = |name: &str| {
            client_capabilities
                .iter()
                .any(|capability| capability == name)
        };
        let resume: Option<DaemonResumeCursor> = args
            .get("resumeCursor")
            .filter(|cursor| !cursor.is_null())
            .and_then(|cursor| serde_json::from_value(cursor.clone()).ok());
        let id = self.attached_session(args)?;
        let composed = self.compose(args, Need::Whole).await?;
        let ((generation, sequence), _) = self
            .runtime
            .stream_view(&id)
            .context("the session closed")?;
        let display: Vec<DisplayRow<'_>> = composed
            .transcript
            .branch
            .iter()
            .filter_map(BranchRow::display)
            .collect();
        let (mut messages, history_before, last_user_prompt_ms) = if has("windowed_snapshot") {
            let (messages, first, _, more) = page(
                &display,
                &TranscriptPage::End {
                    before: None,
                    limit: ATTACH_TAIL_MESSAGE_BUDGET,
                },
            )
            .unwrap_or_default();
            // The resume marker only rides a snapshot with older history.
            (
                messages,
                first.as_str().filter(|_| more).map(str::to_string),
                more.then(|| composed.transcript.last_user_prompt_ms())
                    .flatten(),
            )
        } else {
            (composed.transcript.context_messages(), None, None)
        };
        if has("elide_snapshot_images") {
            elide_image_payloads(&mut messages);
        }
        let cursor = json!({ "generation": generation, "sequence": sequence });
        let replay = pa_types::daemon::replay_info(resume.as_ref(), sequence, &generation);
        let mut snapshot = json!({
            "activeSessionId": id,
            "summary": composed.summary,
            "state": composed.state()?,
            "messages": messages,
            "lastEventSequence": sequence,
            "lastEventCursor": cursor,
            "children": [],
        });
        if let Some(entry) = history_before {
            snapshot["historyBeforeEntryId"] = json!(entry);
            if let Some(ms) = last_user_prompt_ms {
                snapshot["lastUserPromptMs"] = json!(ms);
            }
        }
        let mut result = json!({
            "protocol": {
                "name": pa_types::daemon::DAEMON_PROTOCOL_NAME,
                "version": pa_types::daemon::DAEMON_PROTOCOL_VERSION,
            },
            "activeSessionId": id,
        });
        if !capabilities
            .iter()
            .any(|capability| capability == "slim_attach")
        {
            result["state"] = snapshot["summary"].clone();
            result["messages"] = snapshot["messages"].clone();
        }
        result["snapshot"] = snapshot;
        result["replay"] = serde_json::to_value(replay)?;
        result["lastEventSequence"] = json!(sequence);
        result["lastEventCursor"] = cursor;
        result["client"] = json!({
            "id": client_id,
            "capabilities": string_list(args, "clientCapabilities").unwrap_or(capabilities),
        });
        Ok(result)
    }

    /// `transcript.page {shape: "messages"}`: the old `get_messages` reply.
    pub(super) async fn messages_page(&self, args: &Value) -> anyhow::Result<Value> {
        let (id, path, open) = self.session(args)?;
        let page_args = match args.get("page") {
            None | Some(Value::Null) => None,
            Some(page) => Some(
                serde_json::from_value::<TranscriptPage>(page.clone())
                    .context("`page` is not a transcript page")?,
            ),
        };
        // An open session's from its engine; a saved one's as stored.
        let held = if open {
            let live = self.runtime.built_engine(&id).await?;
            Some(HeldTranscript::take(&live, &path).await?)
        } else {
            None
        };
        let transcripts = Arc::clone(&self.transcripts);
        let transcript = tokio::task::spawn_blocking(move || match held {
            Some(held) => Transcript::of_open(&transcripts, &path, held, Need::Whole),
            None => transcripts.read(&path, open, None),
        })
        .await
        .context("the transcript's thread panicked")??;
        let elide = string_list(args, "capabilities")
            .is_some_and(|named| named.iter().any(|name| name == "elide_snapshot_images"));
        let Some(request) = page_args else {
            let mut messages = transcript.context_messages();
            if elide {
                elide_image_payloads(&mut messages);
            }
            return Ok(json!({ "messages": messages }));
        };
        // The page is read against the attached branch: appends keep its
        // leaf on the branch, navigation to another branch does not.
        let history_leaf = match args.get("historyLeafId").map(Value::as_str) {
            Some(Some(leaf)) if transcript.branch.iter().any(|row| row.id == leaf) => {
                leaf.to_string()
            }
            Some(_) => anyhow::bail!(BRANCH_CHANGED),
            None => transcript.leaf.clone().unwrap_or_default(),
        };
        let display: Vec<DisplayRow<'_>> = transcript
            .branch
            .iter()
            .filter_map(BranchRow::display)
            .collect();
        let (mut messages, first, last, more) = page(&display, &request).context(BRANCH_CHANGED)?;
        if elide {
            elide_image_payloads(&mut messages);
        }
        Ok(json!({
            "messages": messages,
            "firstEntryId": first,
            "lastEntryId": last,
            "more": more,
            "historyLeafId": history_leaf,
        }))
    }
}

#[cfg(test)]
mod tests {
    use std::borrow::Cow;

    use pa_types::daemon::TranscriptPage;
    use pa_types::session::FileEntry;
    use serde_json::{json, Value};

    use super::{page, Need, Transcript};

    /// The transcript of stored rows: its branch runs back from the last row
    /// to the header through rows of every kind (one this version does not
    /// model too), and its counts read every row, off the branch too.
    #[test]
    fn a_transcript_walks_its_branch_and_counts_every_row() {
        let row = |row: Value| serde_json::from_value::<FileEntry>(row).expect("a row");
        let user = |id: &str, parent: Option<&str>, text: &str, at: u64| {
            row(json!({ "type": "message", "id": id, "parentId": parent,
                "timestamp": "2026-01-01T00:00:00.000Z",
                "message": { "role": "user", "content": text, "timestamp": at } }))
        };
        let entries = [
            row(json!({ "type": "session", "id": "s", "version": 3,
                "timestamp": "2026-01-01T00:00:00.000Z", "cwd": "/" })),
            user("u1", None, "", 1),
            user("u2", Some("u1"), "first words", 2),
            user("off", Some("u1"), "another branch", 9),
            row(json!({ "type": "future_row", "id": "x", "parentId": "u2" })),
            user("u3", Some("x"), "latest", 3),
        ];
        let transcript = Transcript::of_entries(&entries, None, Need::Whole).expect("a transcript");
        let branch: Vec<(&str, &str)> = transcript
            .branch
            .iter()
            .map(|row| (row.kind.as_str(), row.id.as_str()))
            .collect();
        assert_eq!(
            (
                branch,
                transcript.message_count,
                transcript.first_message.as_deref(),
                transcript.last_context_ms,
                transcript.leaf.as_deref()
            ),
            (
                vec![
                    ("message", "u1"),
                    ("message", "u2"),
                    ("future_row", "x"),
                    ("message", "u3")
                ],
                4,
                Some("first words"),
                Some(3),
                Some("u3")
            )
        );
    }

    /// A page never splits a tool call from its result: an end page whose cut
    /// falls on a result starts at its call, and a start page that would end
    /// on a call ends before it; a call outside the rows around the cut does
    /// not move it, and an anchor off the branch is no page.
    #[test]
    fn pages_cut_where_no_call_is_split_from_its_result() {
        let messages = [
            ("u1", json!({ "role": "user", "content": "q1" })),
            (
                "a1",
                json!({ "role": "assistant", "content": [
                { "type": "toolCall", "id": "c1", "name": "eval", "arguments": {} }] }),
            ),
            (
                "t1",
                json!({ "role": "toolResult", "toolCallId": "c1", "content": [] }),
            ),
            (
                "a2",
                json!({ "role": "assistant", "content": [{ "type": "text", "text": "done" }] }),
            ),
            ("u2", json!({ "role": "user", "content": "q2" })),
        ];
        let display: Vec<_> = messages
            .iter()
            .map(|(id, message)| (*id, Cow::Borrowed(message)))
            .collect();
        let ids = |request: &TranscriptPage| {
            let (messages, first, last, more) = page(&display, request).expect("a page");
            (messages.len(), first, last, more)
        };
        assert_eq!(
            [
                ids(&TranscriptPage::End {
                    before: None,
                    limit: 3
                }),
                ids(&TranscriptPage::End {
                    before: Some("u2".to_string()),
                    limit: 1
                }),
                ids(&TranscriptPage::Start {
                    after: None,
                    until: Some("a2".to_string()),
                    limit: 2,
                }),
                ids(&TranscriptPage::Start {
                    after: Some("t1".to_string()),
                    until: None,
                    limit: 5
                }),
            ],
            [
                (4, json!("a1"), json!("u2"), true),
                (1, json!("a2"), json!("a2"), true),
                (1, json!("u1"), json!("u1"), true),
                (2, json!("a2"), json!("u2"), false),
            ]
        );
        assert!(page(
            &display,
            &TranscriptPage::End {
                before: Some("gone".to_string()),
                limit: 1
            }
        )
        .is_none());
    }
}
