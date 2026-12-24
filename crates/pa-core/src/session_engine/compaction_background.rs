//! Background (ahead-of-time) compaction (`compaction.backgroundPercent`).
//!
//! Past a soft threshold below the effective one
//! ([`compaction::background_compaction_due`]) a turn boundary starts the
//! compaction's PREPARE and SUMMARIZE on the session's runtime and returns at
//! once: the summary covers the branch as it stood when the run started, and
//! nothing waits on it. The compaction that comes due later
//! ([`AgentSession::compact`] with no instructions) adopts the prepared
//! summary instead of making its own summary call, through the same COMMIT
//! as a foreground run: the prefix must still be on the active branch with no
//! compaction after it, and every row appended since rides the kept tail
//! behind the summary verbatim. A prepared summary is discarded, and the
//! compaction summarizes in the foreground as before, when the branch moved
//! or was compacted meanwhile, when its run failed or was aborted, when the
//! compaction names instructions, or when the context it would leave is
//! still past the soft threshold. The run ends with the session's lifetime,
//! `dispose_kernel` and `abort_compaction`; its calls bill the session like
//! a foreground summary (the committed row carries them, a discarded run
//! records them as `compaction_discarded` usage).
//!
//! Idle compaction ([`AgentSession::idle_compaction_due`],
//! [`AgentSession::compact_idle`]): the background summary is written at the
//! turn boundary, while the turn's prompt cache is still warm, so its request
//! reads the cached prefix. A session that then sits idle until that cache
//! entry expires (`cache_warming::CacheHorizon`, which the warmer extends while
//! it keeps the entry warm) would send its whole context uncached with the
//! next prompt; before that prompt the prepared summary commits instead, with
//! no model call, so the prompt writes the smaller compacted context. A summary
//! still running, or one that no longer fits, is left alone: idle compaction
//! never summarizes in the foreground.

use std::sync::Arc;

use pa_types::session::{EntryBase, FileEntry};

use super::compact_session::{
    commit_attempt, prepare_attempt, summarize_attempt, CompactOptions, CompactOutcome, CompactRun,
    CompactionAttempt, PreparedCompaction, SummaryBill,
};
use super::compaction_arms::UncommittedSummaries;
use super::{compaction, AgentSession};

/// What became of a background compaction, for the run's telemetry counts.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BackgroundCompactionEvent {
    /// A summary started ahead of the threshold.
    Started,
    /// The compaction that came due committed the prepared summary.
    Used,
    /// The prepared summary was stale, failed, aborted or not wanted.
    Discarded,
    /// A prepared summary committed before a prompt that found the session's
    /// prompt cache expired (idle compaction).
    Idle,
}

/// A summary prepared ahead of the threshold: the attempt it summarized (its
/// prefix leaf decides whether it still commits), the entry to persist, and
/// the summary calls' spend until it commits.
pub(crate) struct PreparedBackground {
    attempt: CompactionAttempt,
    prepared: PreparedCompaction,
    summaries: UncommittedSummaries,
}

/// The session's one background compaction run. Dropping it aborts the run
/// (its summary request is dropped; the spend so far records as discarded).
pub(crate) struct BackgroundCompaction {
    controller: Arc<pa_agent::abort::AbortController>,
    task: tokio::task::JoinHandle<anyhow::Result<PreparedBackground>>,
}

impl Drop for BackgroundCompaction {
    fn drop(&mut self) {
        self.controller.abort();
        self.task.abort();
    }
}

/// The id the post-commit context estimate gives the compaction row it
/// imagines on top of the leaf; never written.
const PROSPECTIVE_COMPACTION_ID: &str = "background-compaction-prospective";

impl AgentSession {
    /// Whether a background compaction should start at this turn boundary:
    /// none is running or prepared, and the live context sits past the soft
    /// threshold but not past the effective one
    /// ([`compaction::background_compaction_due`]).
    pub async fn background_compaction_due(&self, model: &pa_types::ai::Model) -> bool {
        if self
            .background_compaction
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .is_some()
        {
            return false;
        }
        let (messages, max_output_tokens) = self.live_compaction_context(model).await;
        compaction::background_compaction_due(
            &messages,
            model.context_window,
            max_output_tokens,
            &self.compaction_settings(),
            // The images the request view keeps, as the provider sizes them.
            compaction::ImageCosting::Request {
                model,
                max_in_context: self.max_images_in_context,
            },
        )
    }

    /// Start summarizing the branch as it stands now on the session's runtime
    /// and return at once; nothing waits on the run. The compaction that
    /// comes due adopts its summary. A run already running or prepared is
    /// kept.
    pub fn start_background_compaction(
        &self,
        model: &pa_types::ai::Model,
        api_key: Option<String>,
    ) {
        let mut slot = self
            .background_compaction
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if slot.is_some() {
            return;
        }
        let controller = Arc::new(pa_agent::abort::AbortController::new());
        let signal = controller.signal();
        let session = Arc::clone(&self.session);
        let settings = self.compaction_settings();
        let auxiliary = self.auxiliary_model.clone();
        let semantic_edges = self.semantic_edges();
        let store = Arc::clone(&self.usage_store);
        let refinements_enabled = self.harness_refinements_enabled();
        let telemetry = self.skill_telemetry.clone();
        let model = model.clone();
        let agent = Arc::clone(&self.agent);
        let task = tokio::spawn(async move {
            let native = super::compaction_arms::native_compaction_inputs(&agent, &settings).await;
            let options = CompactOptions {
                model,
                api_key,
                custom_instructions: None,
                settings,
                abort: Some(&signal),
                // Rendered fresh when the summary is adopted.
                harness_digest: None,
                auxiliary: auxiliary.as_ref(),
                // Nobody watches a background summary stream.
                summary_delta: None,
                semantic_edges,
                native,
            };
            let (mut attempt, session_id) = {
                let session = session.lock().await;
                let attempt = prepare_attempt(&session, &options)
                    .map_err(|skip| anyhow::anyhow!(skip.user_message()))?;
                (attempt, session.get_session_id().to_string())
            };
            if !refinements_enabled {
                attempt.history = super::refinement_gate::without_refinements(attempt.history);
                attempt.turn_prefix_messages =
                    super::refinement_gate::without_refinements(attempt.turn_prefix_messages);
            }
            let summaries = UncommittedSummaries {
                store,
                session_id,
                bill: SummaryBill::default(),
            };
            let prepared = summarize_attempt(&attempt, &options, &summaries.bill).await?;
            if let Some(telemetry) = &telemetry {
                telemetry.note_summary(&prepared);
            }
            Ok(PreparedBackground {
                attempt,
                prepared,
                summaries,
            })
        });
        *slot = Some(BackgroundCompaction { controller, task });
        drop(slot);
        self.note_background_compaction(BackgroundCompactionEvent::Started);
    }

    /// Whether a prompt about to start should first commit the prepared
    /// background summary: its run has finished and the session's prompt
    /// cache entry has expired, so committing it gives up no cached prefix.
    pub fn idle_compaction_due(&self) -> bool {
        self.prompt_cache.has_expired()
            && self
                .background_compaction
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .as_ref()
                .is_some_and(|run| run.task.is_finished())
    }

    /// Commit the summary prepared in the background, as the compaction that
    /// comes due would ([`AgentSession::compact`] with no instructions), but
    /// never summarize: with no summary to adopt (or one that no longer fits)
    /// the outcome is a skip.
    ///
    /// # Errors
    ///
    /// As [`AgentSession::compact`].
    pub async fn compact_idle(
        &self,
        model: &pa_types::ai::Model,
        api_key: Option<String>,
    ) -> anyhow::Result<CompactOutcome> {
        let outcome = self
            .compact_with(
                None,
                model,
                api_key,
                None,
                super::compaction_arms::ForegroundSummary::Withheld,
            )
            .await?;
        if let CompactOutcome::Ran(_) = &outcome {
            self.note_background_compaction(BackgroundCompactionEvent::Idle);
        }
        Ok(outcome)
    }

    /// Abort a background compaction and throw its summary away; nothing
    /// when none runs or waits.
    pub fn discard_background_compaction(&self) {
        if self.take_background_compaction().is_some() {
            self.note_background_compaction(BackgroundCompactionEvent::Discarded);
        }
    }

    /// The COMMIT of a summary prepared in the background, for a compaction
    /// that came due (waiting for the run when it is still summarizing).
    /// `None` when there was none or it was discarded: the caller summarizes
    /// in the foreground.
    ///
    /// # Errors
    ///
    /// The abort marker of the caller's run, or the durable append's I/O
    /// error; the prepared summary is discarded either way.
    pub(super) async fn adopt_background_compaction(
        &self,
        options: &CompactOptions<'_>,
        started_at: std::time::Instant,
    ) -> anyhow::Result<Option<CompactOutcome>> {
        let Some(mut background) = self.take_background_compaction() else {
            return Ok(None);
        };
        // Instructions ask for a summary of their own.
        if options.custom_instructions.is_some() {
            drop(background);
            self.note_background_compaction(BackgroundCompactionEvent::Discarded);
            return Ok(None);
        }
        let finished = (&mut background.task).await;
        // Ended before the attempt can drop: a discarded attempt records its
        // ledger compaction as cancelled.
        drop(background);
        let Ok(Ok(PreparedBackground {
            mut attempt,
            mut prepared,
            summaries,
        })) = finished
        else {
            // The run failed, was aborted or panicked; its spend recorded as it ended.
            self.note_background_compaction(BackgroundCompactionEvent::Discarded);
            return Ok(None);
        };
        (
            prepared.entry.harness_digest,
            prepared.entry.harness_state_fingerprint,
        ) = self.harness_digest_inputs().await.map_or_default(|inputs| {
            let render = inputs.render_with_fingerprint();
            (Some(render.digest), Some(render.state_fingerprint))
        });
        let (_, max_output_tokens) = self.live_compaction_context(&options.model).await;
        // The context the adopted summary must leave: under the soft threshold,
        // or the effective one when background compaction was turned off since;
        // 0 is a window no automatic compaction sizes, which bounds nothing.
        let ceiling = compaction::background_threshold(
            options.model.context_window,
            max_output_tokens,
            &options.settings,
        )
        .unwrap_or_else(|| {
            compaction::compaction_threshold(
                options.model.context_window,
                max_output_tokens,
                &options.settings,
            )
        });
        let committed = {
            let mut session = self.session.lock().await;
            let mut entries = session.retained_entries().to_vec();
            let leaf = session.get_leaf_id().map(str::to_string);
            let tokens_before = compaction::estimate_context_tokens(
                &crate::session::build_session_context(&entries, leaf.as_deref()).messages,
                compaction::ImageCosting::Request {
                    model: &options.model,
                    max_in_context: self.max_images_in_context,
                },
            )
            .tokens;
            prepared.result.tokens_before = tokens_before;
            prepared.entry.tokens_before = tokens_before;
            entries.push(FileEntry::Compaction {
                payload: prepared.entry.clone(),
                base: EntryBase {
                    id: Some(PROSPECTIVE_COMPACTION_ID.to_string()),
                    parent_id: leaf,
                    timestamp: None,
                    rest: pa_types::JsonMap::new(),
                },
            });
            let tokens_after: u64 =
                crate::session::build_session_context(&entries, Some(PROSPECTIVE_COMPACTION_ID))
                    .messages
                    .iter()
                    .map(compaction::estimate_tokens)
                    .sum();
            if ceiling == 0 || tokens_after < ceiling {
                commit_attempt(&mut session, &mut attempt, &prepared, options.abort)
            } else {
                Ok(false)
            }
        };
        match committed {
            Ok(true) => {
                // The committed row carries the summary calls.
                summaries.bill.take();
                self.note_background_compaction(BackgroundCompactionEvent::Used);
                Ok(Some(CompactOutcome::Ran(Box::new(CompactRun {
                    result: prepared.result,
                    entry: prepared.entry,
                    duration_ms: started_at.elapsed().as_millis() as u64,
                    kernel_state: None,
                    strategy: prepared.strategy,
                }))))
            }
            Ok(false) => {
                self.record_model_usage(summaries.bill.take()).await;
                self.note_background_compaction(BackgroundCompactionEvent::Discarded);
                Ok(None)
            }
            Err(error) => {
                self.record_model_usage(summaries.bill.take()).await;
                self.note_background_compaction(BackgroundCompactionEvent::Discarded);
                Err(error)
            }
        }
    }

    fn take_background_compaction(&self) -> Option<BackgroundCompaction> {
        self.background_compaction
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
    }

    fn note_background_compaction(&self, event: BackgroundCompactionEvent) {
        if let Some(telemetry) = &self.skill_telemetry {
            telemetry.note_background_compaction(event);
        }
    }
}
