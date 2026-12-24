//! The per-session counters' recording seams: each `note_*` folds one
//! occurrence into the counters that ride `agent session ended` and the
//! capability events.

use std::sync::Arc;

use pa_telemetry::Properties;
use pa_types::question::QuestionStatus;
use pa_types::todo::{TodoList, TodoStatus};
use serde_json::Value;

use super::{
    BetterTelemetryFact, CounterValues, EventWorkerFact, GoalTelemetryFact, SessionCounters,
};

impl SessionCounters {
    /// Install the live opt-out switch. The engine calls this at the
    /// counters' creation, ahead of the MCP and kernel counting seams,
    /// so no event can count before the switch is in place. A second
    /// call is ignored (the first switch wins).
    pub fn set_telemetry_enabled(&self, telemetry_enabled: Arc<dyn Fn() -> bool + Send + Sync>) {
        let _ = self.telemetry_enabled.set(telemetry_enabled);
    }

    /// Count only while telemetry is on, so turning it on later never
    /// sends what happened while it was off.
    pub(super) fn with(&self, update: impl FnOnce(&mut CounterValues)) {
        if self
            .telemetry_enabled
            .get()
            .is_some_and(|telemetry_enabled| !telemetry_enabled())
        {
            return;
        }
        update(
            &mut self
                .inner
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner),
        );
    }

    /// One provider request whose view thinned aged tool results (counts
    /// only; no result text uploads).
    pub fn note_context_thinning(
        &self,
        stats: &crate::session_engine::context_thinning::ThinningStats,
    ) {
        self.with(|values| {
            values.context_thinned_request_count += 1;
            values.context_thinned_result_count += stats.thinned_results;
            values.context_thinned_chars_saved += stats.chars_saved;
            values.context_thinned_tokens_saved += stats.tokens_saved();
        });
    }

    /// A kernel `todo.set`/`todo.update` committed `next` over `previous`: a set counts once,
    /// and each item that became `done` or `dropped` counts once (text never uploads).
    pub fn note_todo_change(&self, previous: &TodoList, next: &TodoList) {
        let newly = |status: TodoStatus| {
            next.items
                .iter()
                .filter(|item| {
                    item.status == status
                        && !previous
                            .items
                            .iter()
                            .any(|old| old.id == item.id && old.status == status)
                })
                .count() as u64
        };
        let replaced = previous.items.len() != next.items.len()
            || previous
                .items
                .iter()
                .zip(&next.items)
                .any(|(old, new)| old.id != new.id || old.text != new.text);
        self.with(|values| {
            values
                .capabilities
                .add("todo_list_set_count", u64::from(replaced));
            values
                .capabilities
                .add("todo_item_done_count", newly(TodoStatus::Done));
            values
                .capabilities
                .add("todo_item_dropped_count", newly(TodoStatus::Dropped));
        });
    }

    /// A kernel `ask(...)` settled with `status` (the question never uploads).
    pub fn note_question(&self, status: QuestionStatus) {
        let outcome = match status {
            QuestionStatus::Answered => "question_answered_count",
            QuestionStatus::Declined => "question_declined_count",
            QuestionStatus::TimedOut => "question_timed_out_count",
            QuestionStatus::NoUser => "question_no_user_count",
            QuestionStatus::Cancelled => "question_cancelled_count",
            QuestionStatus::Interrupted => "question_interrupted_count",
        };
        self.with(|values| {
            values.capabilities.add("question_asked_count", 1);
            values.capabilities.add(outcome, 1);
        });
    }

    /// Add `count` to one capability adoption property (a name its pa-telemetry rule file
    /// declares). Counts only: never a name, a path, or content.
    pub(crate) fn note_capability(&self, property: &'static str, count: u64) {
        self.with(|values| values.capabilities.add(property, count));
    }

    /// One goal verification or budget fact (counts only: never a command or judge text).
    pub fn note_goal(&self, fact: GoalTelemetryFact) {
        self.with(|values| {
            let counts = &mut values.goal;
            let counter = match fact {
                GoalTelemetryFact::CheckRun => &mut counts.check_runs,
                GoalTelemetryFact::CheckFailed => &mut counts.check_failures,
                GoalTelemetryFact::CheckSkipped => &mut counts.check_skips,
                GoalTelemetryFact::JudgeCall => &mut counts.judge_calls,
                GoalTelemetryFact::JudgeNotMet => &mut counts.judge_not_met,
                GoalTelemetryFact::TokenBudgetStop => &mut counts.token_budget_stops,
                GoalTelemetryFact::CostBudgetStop => &mut counts.cost_budget_stops,
            };
            *counter += 1;
        });
    }

    /// One `/better` fact (counts only: never a prompt, a rewrite, or a path).
    pub fn note_better(&self, fact: BetterTelemetryFact) {
        self.note_capability(
            match fact {
                BetterTelemetryFact::Run => "better_run_count",
                BetterTelemetryFact::Completed => "better_completed_count",
                BetterTelemetryFact::Cancelled => "better_cancelled_count",
                BetterTelemetryFact::Failed => "better_failed_count",
                BetterTelemetryFact::SentAsIs => "better_sent_as_is_count",
                BetterTelemetryFact::Edited => "better_edited_count",
                BetterTelemetryFact::Discarded => "better_discarded_count",
                BetterTelemetryFact::BriefRun => "better_brief_run_count",
                BetterTelemetryFact::BriefUnchanged => "better_brief_unchanged_count",
                BetterTelemetryFact::VerificationPass => "better_verification_pass_count",
                BetterTelemetryFact::CheckRound => "better_check_round_count",
                BetterTelemetryFact::CheckPassed => "better_check_passed_count",
                BetterTelemetryFact::CheckFailed => "better_check_failed_count",
            },
            1,
        );
    }

    /// One kernel `web.read` (counts only: never the URL or the content).
    /// The session's Responses transport counts (the provider layer keeps them; session end
    /// snapshots them here).
    pub(crate) fn note_responses_transport(
        &self,
        counts: pa_ai::responses_transport::ResponsesTransportCounts,
    ) {
        self.with(|values| values.responses_transport = counts);
    }

    /// The worker process's endpoint discovery counts (one worker serves one session; session end
    /// snapshots them here).
    pub(crate) fn note_endpoint_discovery(
        &self,
        counts: pa_ai::responses_transport::DiscoveryCounts,
    ) {
        self.with(|values| values.endpoint_discovery = counts);
    }

    pub(crate) fn note_web_read(
        &self,
        outcome: crate::web_read::ReadOutcome,
        elapsed: std::time::Duration,
    ) {
        use crate::web_read::{ReadKind, ReadOutcome};
        self.with(|values| {
            let counts = &mut values.capabilities;
            counts.add("web_read_count", 1);
            match outcome {
                ReadOutcome::Read { kind, truncated } => {
                    counts.add(
                        match kind {
                            ReadKind::Site => "web_read_site_count",
                            ReadKind::Pdf => "web_read_pdf_count",
                            ReadKind::Page => "web_read_page_count",
                            ReadKind::Transformed => "web_read_transformed_count",
                        },
                        1,
                    );
                    counts.add("web_read_truncated_count", u64::from(truncated));
                }
                ReadOutcome::Failed => counts.add("web_read_failed_count", 1),
            }
            counts.raise(
                "web_read_max_ms",
                u64::try_from(elapsed.as_millis()).unwrap_or(u64::MAX),
            );
        });
    }

    /// One kernel `web.crawl` (counts only: never a URL, a pattern, or content).
    pub(crate) fn note_web_crawl(&self, outcome: crate::web_crawl::CrawlOutcome) {
        use crate::web_crawl::Render;
        self.with(|values| {
            let counts = &mut values.capabilities;
            counts.add("web_crawl_count", 1);
            counts.add(
                match outcome.render {
                    Render::Http => "web_crawl_plain_count",
                    Render::Browser => "web_crawl_rendered_count",
                    Render::Smart => "web_crawl_smart_count",
                },
                1,
            );
            match outcome.pages {
                Some(pages) => counts.add("web_crawl_page_count", pages as u64),
                None => counts.add("web_crawl_failed_count", 1),
            }
            counts.add("web_crawl_identity_count", u64::from(outcome.identity));
            counts.add("web_crawl_warc_count", u64::from(outcome.archived));
            counts.add(
                "web_crawl_transformed_count",
                u64::from(outcome.per_page.shaped),
            );
            counts.add(
                "web_crawl_extract_count",
                u64::from(outcome.per_page.extracted),
            );
            counts.add(
                "web_crawl_session_cookie_count",
                u64::from(outcome.per_page.session_cookies),
            );
            if let Some(calls) = outcome.per_page.automation_calls {
                counts.add("web_crawl_automate_count", 1);
                counts.add("web_crawl_automate_model_call_count", u64::from(calls));
            }
            counts.raise(
                "web_crawl_max_ms",
                u64::try_from(outcome.elapsed.as_millis()).unwrap_or(u64::MAX),
            );
        });
    }

    /// One kernel `web.capture` (counts only: never a URL, a path, or content).
    pub(crate) fn note_web_capture(&self, outcome: crate::web_crawl::CaptureOutcome) {
        self.with(|values| {
            let counts = &mut values.capabilities;
            match outcome.kind {
                crate::web_crawl::CaptureKind::Screenshot { marks, .. } => {
                    counts.add("web_screenshot_count", 1);
                    counts.add("web_screenshot_marked_count", u64::from(marks));
                }
                crate::web_crawl::CaptureKind::Pdf { .. } => counts.add("web_pdf_count", 1),
            }
            counts.add("web_capture_failed_count", u64::from(!outcome.ok));
            counts.add(
                "web_capture_session_cookie_count",
                u64::from(outcome.session_cookies),
            );
        });
    }

    /// One kernel `web.automate` (counts only: never a URL, a goal, a model, or a key).
    pub(crate) fn note_web_automate(&self, outcome: crate::web_crawl::AutomateOutcome) {
        use crate::web_crawl::AutomateOutcome;
        self.with(|values| {
            let counts = &mut values.capabilities;
            match outcome {
                AutomateOutcome::Refused => counts.add("web_automate_refused_count", 1),
                AutomateOutcome::Ran { ok, steps, calls } => {
                    counts.add("web_automate_count", 1);
                    counts.add("web_automate_failed_count", u64::from(!ok));
                    counts.add("web_automate_step_count", steps as u64);
                    counts.add("web_automate_model_call_count", u64::from(calls));
                }
            }
        });
    }

    /// One kernel `web.extract` (counts only: never a URL, a selector, or a value).
    pub(crate) fn note_web_extract(&self, outcome: crate::web_crawl::ExtractOutcome) {
        self.with(|values| {
            let counts = &mut values.capabilities;
            counts.add("web_extract_count", 1);
            counts.add("web_extract_failed_count", u64::from(!outcome.ok));
        });
    }

    /// One kernel `fs.grep`/`fs.glob`/`fs.find` (counts only: never a pattern or a path).
    pub(crate) fn note_fs_search(&self, fact: crate::fs_search::SearchFact) {
        use crate::fs_search::FsOperation;
        self.with(|values| {
            let counts = &mut values.capabilities;
            counts.add(
                match fact.operation {
                    FsOperation::Grep => "fs_grep_count",
                    FsOperation::Glob => "fs_glob_count",
                    FsOperation::Find => "fs_find_count",
                },
                1,
            );
            match fact.results {
                Some(results) => counts.add("fs_search_result_count", results as u64),
                None => counts.add("fs_search_failed_count", 1),
            }
            counts.add("fs_search_truncated_count", u64::from(fact.truncated));
            match fact.listing {
                Some(crate::fs_search::ListingUse::Hit) => {
                    counts.add("fs_listing_cache_hit_count", 1);
                }
                Some(crate::fs_search::ListingUse::Miss) => {
                    counts.add("fs_listing_cache_miss_count", 1);
                }
                Some(crate::fs_search::ListingUse::Walked) | None => {}
            }
            counts.raise(
                "fs_search_max_ms",
                u64::try_from(fact.elapsed.as_millis()).unwrap_or(u64::MAX),
            );
        });
    }

    /// One kernel `fs.read`/`fs.edit` (counts only: never a path or content).
    /// One whole-file re-read of a seen file and how it was shown (never a path or content).
    pub(crate) fn note_reread(&self, fact: crate::fs_edit::RereadFact) {
        use crate::fs_edit::RereadFact;
        self.note_capability(
            match fact {
                RereadFact::Unchanged => "fs_reread_unchanged_count",
                RereadFact::Diff => "fs_reread_diff_count",
                RereadFact::Full => "fs_reread_full_count",
            },
            1,
        );
    }

    pub(crate) fn note_fs_edit(&self, fact: crate::fs_edit::EditFact) {
        use crate::fs_edit::{EditFact, FsEditOperation};
        self.with(|values| {
            let counts = &mut values.capabilities;
            match fact {
                EditFact::Read { lines } => {
                    counts.add("fs_read_count", 1);
                    counts.add("fs_read_line_count", lines as u64);
                }
                EditFact::Outlined { definitions } => {
                    counts.add("fs_outline_count", 1);
                    counts.add("fs_outline_definition_count", definitions as u64);
                }
                EditFact::Applied { edits } => {
                    counts.add("fs_edit_count", 1);
                    counts.add("fs_edit_op_count", edits as u64);
                }
                EditFact::Rejected { stale } => {
                    counts.add("fs_edit_rejected_count", 1);
                    counts.add("fs_edit_stale_anchor_count", stale as u64);
                }
                EditFact::Failed {
                    operation: FsEditOperation::Read,
                } => counts.add("fs_read_failed_count", 1),
                EditFact::Failed {
                    operation: FsEditOperation::Edit,
                } => counts.add("fs_edit_failed_count", 1),
                EditFact::Written { created } => {
                    counts.add("fs_write_count", 1);
                    counts.add("fs_write_created_count", u64::from(created));
                }
                EditFact::Failed {
                    operation: FsEditOperation::Write,
                } => counts.add("fs_write_failed_count", 1),
            }
        });
    }

    /// One kernel `schedule.add/list/cancel` call (counts only: never a prompt or a schedule).
    pub(crate) fn note_repl_schedule(&self, fact: crate::session_engine::runtime::ScheduleFact) {
        use crate::session_engine::runtime::ScheduleFact;
        self.note_capability(
            match fact {
                ScheduleFact::AddedOnce => "schedule_once_added_count",
                ScheduleFact::AddedRecurring => "schedule_recurring_added_count",
                ScheduleFact::Listed => "schedule_list_count",
                ScheduleFact::Cancelled => "schedule_cancelled_count",
                ScheduleFact::Rejected => "schedule_rejected_count",
            },
            1,
        );
    }

    /// One kernel `checkpoint.*` call (counts only: never a label or a path).
    pub(crate) fn note_repl_checkpoint(
        &self,
        fact: crate::session_engine::checkpoint_host::CheckpointFact,
    ) {
        use crate::session_engine::checkpoint_host::CheckpointFact;
        self.note_capability(
            match fact {
                CheckpointFact::Created => "checkpoint_created_count",
                CheckpointFact::Listed => "checkpoint_list_count",
                CheckpointFact::Restored => "checkpoint_restored_count",
                CheckpointFact::RestoreDeclined => "checkpoint_restore_declined_count",
                CheckpointFact::RestoreDisabled => "checkpoint_restore_disabled_count",
                CheckpointFact::Failed => "checkpoint_failed_count",
            },
            1,
        );
    }

    /// One step in a backgrounded cell's life (counts only: never code, output, or an id).
    pub(crate) fn note_background_cell(&self, fact: crate::kernel::shared::BackgroundCellFact) {
        use crate::kernel::shared::BackgroundCellFact;
        self.note_capability(
            match fact {
                BackgroundCellFact::Backgrounded => "cell_backgrounded_count",
                BackgroundCellFact::EndedOk { .. } => "cell_background_ok_count",
                BackgroundCellFact::EndedWithError { .. } => "cell_background_error_count",
                BackgroundCellFact::Interrupted => "cell_background_interrupted_count",
            },
            1,
        );
    }

    /// One `job-wait until:` wait, by how far it got (counts only: never a condition or a duration).
    pub(crate) fn note_cell_wait(&self, fact: crate::kernel::shared::CellWaitFact) {
        use crate::kernel::shared::CellWaitFact;
        self.note_capability(
            match fact {
                CellWaitFact::Started => "wait_until_count",
                CellWaitFact::Met => "wait_until_met_count",
                CellWaitFact::TimedOut => "wait_until_timed_out_count",
            },
            1,
        );
    }

    /// One `event.*` call (counts only: never a source name, a payload, or a prompt).
    pub(crate) fn note_event_bus_request(
        &self,
        fact: crate::session_engine::event_bus_host::EventRequestFact,
    ) {
        use crate::session_engine::event_bus_host::EventRequestFact;
        use pa_types::events::EventSourceKind;
        match fact {
            EventRequestFact::SourceDefined { kind } => {
                self.note_capability("event_source_define_count", 1);
                match kind {
                    EventSourceKind::Bus => {}
                    EventSourceKind::Timer => {
                        self.note_capability("event_source_define_timer_count", 1);
                    }
                    EventSourceKind::Watch => {
                        self.note_capability("event_source_define_watch_count", 1);
                    }
                    EventSourceKind::Webhook => {
                        self.note_capability("event_source_define_webhook_count", 1);
                    }
                }
            }
            EventRequestFact::Published { matched } => {
                self.note_capability("event_publish_count", 1);
                self.note_capability("event_publish_matched_count", matched);
            }
            EventRequestFact::Subscribed => self.note_capability("event_subscribe_count", 1),
            EventRequestFact::Unsubscribed => self.note_capability("event_unsubscribe_count", 1),
            EventRequestFact::Other => {}
            EventRequestFact::Failed => self.note_capability("event_request_failed_count", 1),
        }
    }

    /// One event worker fact (counts only: never a brief, a payload, or an answer).
    pub(crate) fn note_event_worker(&self, fact: EventWorkerFact) {
        self.note_capability(
            match fact {
                EventWorkerFact::RanLocal => "event_worker_local_run_count",
                EventWorkerFact::RanWeb => "event_worker_web_run_count",
                EventWorkerFact::RanWorktree => "event_worker_worktree_run_count",
                EventWorkerFact::PatchProduced => "event_worker_patch_count",
                EventWorkerFact::Failed => "event_worker_failed_count",
                EventWorkerFact::Refused => "event_worker_refused_count",
                EventWorkerFact::Dropped => "event_worker_dropped_count",
                EventWorkerFact::CostRefused => "event_worker_cost_refused_count",
            },
            1,
        );
    }

    /// One `autoDelegateLargeReads` decision (counts only: never a result or a summary).
    pub(crate) fn note_auto_delegation(&self, fact: crate::tools::kernel_cell::DelegationFact) {
        use crate::tools::kernel_cell::DelegationFact;
        self.note_capability(
            match fact {
                DelegationFact::Summarized => "auto_delegation_summary_count",
                DelegationFact::BelowThreshold => "auto_delegation_below_threshold_count",
                DelegationFact::Failed => "auto_delegation_failed_count",
                DelegationFact::CostRefused => "auto_delegation_cost_refused_count",
            },
            1,
        );
    }

    /// One `rlm.query` call (counts only: never a prompt, a context, or an answer).
    pub(crate) fn note_query(&self, fact: crate::session_engine::query::QueryFact) {
        use crate::session_engine::query::QueryFact;
        self.note_capability(
            match fact {
                QueryFact::Answered => "query_count",
                QueryFact::Failed => "query_failed_count",
                QueryFact::OtherModel => "query_model_count",
            },
            1,
        );
    }

    /// One fact about the kernel's concurrent work (counts only: never code, a value, or a
    /// duration).
    pub(crate) fn note_concurrency(&self, fact: crate::kernel::shared::ConcurrencyFact) {
        use crate::kernel::shared::ConcurrencyFact;
        match fact {
            ConcurrencyFact::FanOut {
                tasks,
                overlapped,
                failed,
                automatic,
                stopped,
            } => {
                self.note_capability("fan_out_count", 1);
                self.note_capability("fan_out_stopped_task_count", stopped);
                self.note_capability("fan_out_task_count", tasks);
                self.note_capability("fan_out_overlapped_count", overlapped);
                if failed {
                    self.note_capability("fan_out_failed_count", 1);
                }
                if automatic {
                    self.note_capability("fan_out_automatic_count", 1);
                }
            }
            ConcurrencyFact::Parked => self.note_capability("cell_parked_count", 1),
            ConcurrencyFact::JobsDone { jobs } => {
                self.note_capability("jobs_done_notice_count", 1);
                self.note_capability("jobs_done_job_count", jobs);
            }
            ConcurrencyFact::ScopedJobToldAlone => {
                self.note_capability("scoped_job_own_notice_count", 1);
            }
        }
    }

    /// One read of the kernel API reference (counts only: never a topic or a query).
    pub(crate) fn note_reference_lookup(&self, fact: crate::kernel::shared::ReferenceLookupFact) {
        use crate::kernel::shared::ReferenceLookupFact;
        match fact {
            ReferenceLookupFact::Help => self.note_capability("api_help_count", 1),
            ReferenceLookupFact::SearchFound => self.note_capability("api_search_count", 1),
            ReferenceLookupFact::SearchMissed => {
                self.note_capability("api_search_count", 1);
                self.note_capability("api_search_miss_count", 1);
            }
        }
    }

    /// One cell armed with a yield window, by the window's source (a count: never a duration).
    pub(crate) fn note_cell_window(&self, source: crate::kernel::cell_window::CellWindowSource) {
        use crate::kernel::cell_window::CellWindowSource;
        self.note_capability(
            match source {
                CellWindowSource::Learned => "cell_window_learned_count",
                CellWindowSource::ModelTimeout => "cell_window_timeout_count",
                CellWindowSource::Setting => "cell_window_setting_count",
                CellWindowSource::ColdDefault => "cell_window_default_count",
            },
            1,
        );
    }

    /// One spill-store event of this session (counts and bytes: never a handle or text).
    pub(crate) fn note_spill(&self, fact: crate::kernel::spill::SpillFact) {
        use crate::kernel::spill::SpillFact;
        match fact {
            SpillFact::Queued { bytes } => {
                self.note_capability("spill_count", 1);
                // The raw bytes stay in the session: `agent context paging` reports their bucket.
                self.note_capability(super::capability_counts::SPILL_BYTES, bytes);
            }
            SpillFact::NotStored => self.note_capability("spill_not_stored_count", 1),
            SpillFact::Evicted => self.note_capability("spill_evicted_count", 1),
        }
    }

    /// One kernel `ctx.*` read (a count: never a handle or a pattern).
    pub(crate) fn note_ctx_read(&self, read: crate::kernel::spill::host::CtxRead) {
        use crate::kernel::spill::host::CtxRead;
        self.note_capability(
            match read {
                CtxRead::Page => "ctx_page_count",
                CtxRead::Grep => "ctx_grep_count",
                CtxRead::Tail => "ctx_tail_count",
                CtxRead::Info => "ctx_info_count",
            },
            1,
        );
    }

    /// One kernel `worktree` operation (counts only: never a name, a path, or a diff).
    pub(crate) fn note_worktree(&self, fact: crate::worktree_host::WorktreeFact) {
        use crate::worktree_host::WorktreeFact;
        self.note_capability(
            match fact {
                WorktreeFact::Created => "worktree_created_count",
                WorktreeFact::Diffed => "worktree_diff_count",
                WorktreeFact::Merged => "worktree_merged_count",
                WorktreeFact::Branched => "worktree_branched_count",
                WorktreeFact::Conflicted => "worktree_conflict_count",
                WorktreeFact::Removed => "worktree_removed_count",
                WorktreeFact::Failed => "worktree_failed_count",
            },
            1,
        );
    }

    /// One kernel `usage.get()` read (a count: never a cost or a token number).
    pub(crate) fn note_usage_read(&self) {
        self.note_capability("usage_read_count", 1);
    }

    /// One recorded assistant call's billing mode (a count: never its cost or provider).
    pub(crate) fn note_billing_mode(&self, mode: pa_types::billing::BillingMode) {
        self.with(|values| values.billing_modes.add(Some(&mode), 0.0));
    }

    /// One settled `agent_message.wait`, by outcome name (counts only: never a sender or body).
    pub(crate) fn note_agent_message_wait(&self, outcome: &str) {
        self.with(|values| {
            let waits = &mut values.agent_message_waits;
            match outcome {
                "message" => waits.message += 1,
                "timeout" => waits.timeout += 1,
                "cycle" => waits.cycle += 1,
                "no_sender" => waits.no_sender += 1,
                // The wait handler renders only the four outcomes above.
                _ => {}
            }
        });
    }

    /// `agent_message.send` deliveries the rate bucket or a receiver's wake budget refused
    /// (counts: never a target or body).
    pub(crate) fn note_agent_message_refusals(
        &self,
        refusals: crate::session_engine::agent_messaging::AgentMessageRefusals,
    ) {
        self.with(|values| {
            values.agent_message_refusals.throttled += refusals.throttled;
            values.agent_message_refusals.wake_refused += refusals.wake_refused;
        });
    }

    /// One kernel `rlm.abort` (counts only): its outcome, `None` when it failed.
    pub(crate) fn note_rlm_abort(
        &self,
        outcome: Option<crate::session_engine::rlm_host::RlmAbortOutcome>,
    ) {
        use crate::session_engine::rlm_host::RlmAbortOutcome;
        self.note_capability(
            match outcome {
                Some(RlmAbortOutcome::Aborted) => "rlm_abort_aborted_count",
                Some(RlmAbortOutcome::Idle) => "rlm_abort_idle_count",
                None => "rlm_abort_failed_count",
            },
            1,
        );
    }

    /// One observation of the adaptive delegation depth bound (counts only).
    pub(crate) fn note_rlm_depth(&self, change: pa_types::control::DepthChange) {
        use pa_types::control::DepthChange;
        match change {
            DepthChange::Raised => self.note_capability("rlm_depth_raised_count", 1),
            DepthChange::Lowered => self.note_capability("rlm_depth_lowered_count", 1),
            DepthChange::Unchanged => {}
        }
    }

    /// One brief-mode `better` run whose depth followed the remaining delegation bound.
    pub(crate) fn note_scaled_brief(&self) {
        self.note_capability("rlm_depth_scaled_brief_count", 1);
    }

    /// One kernel `rlm.reload()` and the count of skills it added (never a name).
    pub(crate) fn note_repl_reload(&self, skills_added: usize) {
        self.with(|values| {
            values.capabilities.add("repl_reload_count", 1);
            values
                .capabilities
                .add("repl_reload_skills_added_count", skills_added as u64);
        });
    }

    /// One kernel `settings.get()` read (never a value).
    pub(crate) fn note_repl_settings_read(&self) {
        self.note_capability("repl_settings_get_count", 1);
    }

    /// One kernel `mcp.login`: `Some(true)` logged in, `Some(false)` failed, `None` unavailable.
    pub(crate) fn note_kernel_mcp_login(&self, outcome: Option<bool>) {
        self.note_capability(
            match outcome {
                Some(true) => "kernel_mcp_login_count",
                Some(false) => "kernel_mcp_login_failed_count",
                None => "kernel_mcp_login_unavailable_count",
            },
            1,
        );
    }

    /// One kernel MCP tool call, by the form that made it and whether the server's result
    /// transforms reshaped its result, one subscribed resource update queued for the model, or
    /// one join of a stdio server another session already runs (counts only: never a server, a
    /// tool, a resource or arguments).
    pub(crate) fn note_mcp_call(
        &self,
        form: crate::kernel::mcp_calls::McpCallForm,
        result: crate::kernel::mcp_calls::McpResultForm,
    ) {
        use crate::kernel::mcp_calls::{McpCallForm, McpResultForm};
        self.with(|values| {
            let counts = &mut values.capabilities;
            counts.add(
                match form {
                    McpCallForm::Namespace => "mcp_namespace_call_count",
                    McpCallForm::McpCall => "mcp_call_count",
                    McpCallForm::ResourceUpdate => "mcp_resource_update_count",
                    McpCallForm::SharedJoin => "mcp_shared_join_count",
                },
                1,
            );
            match result {
                McpResultForm::Transformed => counts.add("mcp_result_transformed_count", 1),
                McpResultForm::AsReturned => {}
            }
        });
    }

    /// One kernel past-session recall call (counts only: never a query or a session).
    pub(crate) fn note_session_recall(
        &self,
        fact: crate::session_engine::session_search::SessionRecallFact,
    ) {
        use crate::session_engine::session_search::SessionRecallFact;
        self.with(|values| {
            let counts = &mut values.capabilities;
            match fact {
                SessionRecallFact::Searched { hits } => {
                    counts.add("session_search_count", 1);
                    counts.add("session_search_hit_count", hits as u64);
                }
                SessionRecallFact::Read => counts.add("session_search_read_count", 1),
                SessionRecallFact::Failed => counts.add("session_search_failed_count", 1),
            }
        });
    }

    /// One kernel user ping (`agent-send to: 'user`) and whether a user was attached to see it (never the text).
    pub(crate) fn note_notification(&self, delivered: bool) {
        self.with(|values| {
            values.capabilities.add("notify_count", 1);
            values
                .capabilities
                .add("notify_undelivered_count", u64::from(!delivered));
        });
    }

    /// One kernel `rlm.decide(...)` outcome (never the question, the options, or the choice).
    pub(crate) fn note_decision(&self, fact: crate::session_engine::decision::DecideFact) {
        use crate::session_engine::decision::DecideFact;
        self.note_capability(
            match fact {
                DecideFact::Decided => "decide_count",
                DecideFact::Limited => "decide_limited_count",
                DecideFact::Failed => "decide_failed_count",
            },
            1,
        );
    }

    /// One kernel `context-edit` call's facts: results dropped, restored and noted, or a refused
    /// call. Never a handle or a note.
    pub(crate) fn note_context_edit(
        &self,
        fact: crate::session_engine::context_edits::ContextEditFact,
    ) {
        use crate::session_engine::context_edits::ContextEditFact;
        match fact {
            ContextEditFact::Dropped(count) => {
                self.note_capability("context_edit_drop_count", count);
            }
            ContextEditFact::Restored(count) => {
                self.note_capability("context_edit_restore_count", count);
            }
            ContextEditFact::Noted(count) => {
                self.note_capability("context_edit_note_count", count);
            }
            ContextEditFact::Refused => self.note_capability("context_edit_refused_count", 1),
        }
    }

    /// One kernel `model.set_effort(...)`: applied, or refused (the setting is off or the
    /// level invalid). Never the level.
    pub(crate) fn note_effort_switch(&self, applied: bool) {
        self.note_capability(
            if applied {
                "effort_set_count"
            } else {
                "effort_refused_count"
            },
            1,
        );
    }

    /// An MCP connector call (the server name never uploads).
    pub fn note_mcp_connector_use(&self) {
        self.with(|values| values.mcp_connector_use_count += 1);
    }

    /// One kernel boot: cold or revived, its outcome, and its duration.
    pub fn note_kernel_bootstrap(&self, cold: bool, succeeded: bool, duration_ms: u64) {
        self.with(|values| {
            values.kernel_bootstrap_count += 1;
            values.kernel_bootstrap_cold_count += u64::from(cold);
            values.kernel_bootstrap_failed_count += u64::from(!succeeded);
            values.kernel_bootstrap_max_ms = values.kernel_bootstrap_max_ms.max(duration_ms);
        });
    }

    /// One native web search: answered or failed, whether a fallback
    /// answered, whether a keyless engine did, the result count, and the
    /// latency. The query and the provider never upload.
    pub fn note_web_search(
        &self,
        outcome: &Result<crate::web_search::SearchReport, crate::web_search::SearchError>,
    ) {
        self.with(|values| {
            values.web_search_count += 1;
            let elapsed = match outcome {
                Ok(report) => {
                    values.web_search_fallback_count += u64::from(!report.failures.is_empty());
                    values.web_search_keyless_count += u64::from(matches!(
                        report.provider.access(),
                        crate::web_search::ProviderAccess::Keyless
                    ));
                    values.web_search_result_count += report.response.sources.len() as u64;
                    report.elapsed
                }
                Err(error) => {
                    values.web_search_failed_count += 1;
                    error.elapsed
                }
            };
            values.web_search_max_ms = values
                .web_search_max_ms
                .max(u64::try_from(elapsed.as_millis()).unwrap_or(u64::MAX));
        });
    }

    /// One cache-warming refresh went out and answered, costing `cost_usd`.
    pub(crate) fn note_cache_warm_sent(&self, cost_usd: f64) {
        self.with(|values| {
            values.cache_warm_sent_count += 1;
            if cost_usd.is_finite() && cost_usd > 0.0 {
                values.cache_warm_cost_usd += cost_usd;
            }
        });
    }

    /// An armed cache warmer stopped without sending (the saving no longer
    /// cleared the threshold, a cap was reached, or its refresh failed).
    pub(crate) fn note_cache_warm_skipped(&self) {
        self.with(|values| values.cache_warm_skipped_count += 1);
    }

    /// One subdirectory context file joined the conversation (a count: never its path).
    pub(crate) fn note_nested_context_file(&self) {
        self.with(|values| values.nested_context_file_count += 1);
    }

    /// One real request's prompt-cache saving in dollars (negative when its
    /// cache writes cost more than its reads saved).
    pub(crate) fn note_cache_savings(&self, savings_usd: f64) {
        if savings_usd.is_finite() {
            self.with(|values| values.cache_savings_usd += savings_usd);
        }
    }

    pub(in crate::session_engine) fn write_into(&self, properties: &mut Properties) {
        self.with(|values| {
            for (key, value) in [
                ("skill_use_count", values.skill_use_count),
                ("mcp_connector_use_count", values.mcp_connector_use_count),
                ("kernel_bootstrap_count", values.kernel_bootstrap_count),
                (
                    "kernel_bootstrap_cold_count",
                    values.kernel_bootstrap_cold_count,
                ),
                (
                    "kernel_bootstrap_failed_count",
                    values.kernel_bootstrap_failed_count,
                ),
                ("kernel_bootstrap_max_ms", values.kernel_bootstrap_max_ms),
                ("rlm_child_usage_count", values.rlm_child_usage_count),
                ("rlm_child_input_tokens", values.rlm_child_input_tokens),
                ("rlm_child_output_tokens", values.rlm_child_output_tokens),
                (
                    "rlm_child_cache_read_tokens",
                    values.rlm_child_cache_read_tokens,
                ),
                (
                    "rlm_child_cache_write_tokens",
                    values.rlm_child_cache_write_tokens,
                ),
            ] {
                properties.set(key, Value::from(value));
            }
            if values.rlm_child_usage_count > 0 {
                properties.set("rlm_child_cost", Value::from(values.rlm_child_cost));
            }

            // Sessions that never searched keep their ended event unchanged.
            if values.web_search_count > 0 {
                for (key, value) in [
                    ("web_search_count", values.web_search_count),
                    ("web_search_failed_count", values.web_search_failed_count),
                    (
                        "web_search_fallback_count",
                        values.web_search_fallback_count,
                    ),
                    ("web_search_keyless_count", values.web_search_keyless_count),
                    ("web_search_result_count", values.web_search_result_count),
                    ("web_search_max_ms", values.web_search_max_ms),
                ] {
                    properties.set(key, Value::from(value));
                }
            }
            // Sessions that never thinned keep their ended event unchanged.
            if values.context_thinned_request_count > 0 {
                for (key, value) in [
                    (
                        "context_thinned_request_count",
                        values.context_thinned_request_count,
                    ),
                    (
                        "context_thinned_result_count",
                        values.context_thinned_result_count,
                    ),
                    (
                        "context_thinned_chars_saved",
                        values.context_thinned_chars_saved,
                    ),
                    (
                        "context_thinned_tokens_saved",
                        values.context_thinned_tokens_saved,
                    ),
                ] {
                    properties.set(key, Value::from(value));
                }
            }
            // Sessions that never cached or warmed keep their ended event unchanged.
            if values.cache_warm_sent_count + values.cache_warm_skipped_count > 0
                || values.cache_savings_usd != 0.0
            {
                properties.set(
                    "cache_warm_sent_count",
                    Value::from(values.cache_warm_sent_count),
                );
                properties.set(
                    "cache_warm_skipped_count",
                    Value::from(values.cache_warm_skipped_count),
                );
                properties.set(
                    "cache_warm_cost_usd",
                    Value::from(values.cache_warm_cost_usd),
                );
                // The cost kind is non-negative: a session whose writes outweighed
                // its reads reports no saving.
                properties.set(
                    "cache_savings_usd",
                    Value::from(values.cache_savings_usd.max(0.0)),
                );
            }
            // Sessions that loaded no nested context file keep their ended event unchanged.
            if values.nested_context_file_count > 0 {
                properties.set(
                    "nested_context_file_count",
                    Value::from(values.nested_context_file_count),
                );
            }
            for (key, count) in &values.feature_outcomes {
                properties.set(key, Value::from(*count));
            }
        });
    }
}
