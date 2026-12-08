//! The kernel capabilities' standalone adoption events, byte for byte: every capability counter
//! driven through its seam with distinct values, then each event's own properties (the platform
//! base and the session id stripped) serialized in emission order. The expected strings were
//! captured from the per-feature counter structs before the generic capability counter replaced
//! them, so this test pins that the move changed no event name, no property, no value, and no
//! property order. The events emitted among them that no capability manifest claims (goal
//! verification, the transports, billing, messages, error enrichment, the daemon's
//! `session_crashed` event) are pinned the same way: they keep their own emission.

use std::collections::BTreeMap;

use super::*;

/// Drive every capability seam with distinct counts, and the session-end events emitted among
/// them.
fn drive(counters: &SessionCounters) {
    use crate::fs_edit::{EditFact, FsEditOperation, RereadFact};
    use crate::fs_search::{FsOperation, SearchFact};
    use crate::kernel::call_refusals::CallRefusal;
    use crate::kernel::cell_window::CellWindowSource;
    use crate::kernel::command_cache::CacheLookup;
    use crate::kernel::edit_checks::EditCheckOutcome;
    use crate::kernel::edit_matches::EditMatch;
    use crate::kernel::elevation_runs::{ConsentRoute, ElevationOutcome, ElevationRun};
    use crate::kernel::error_context::EnrichmentFact;
    use crate::kernel::git_guard_runs::GitGuardOutcome;
    use crate::kernel::hypotheses::HypothesesRun;
    use crate::kernel::shared::{
        BackgroundCellFact, CellWaitFact, ConcurrencyFact, ReferenceLookupFact,
    };
    use crate::kernel::shell_runs::ShellRun;
    use crate::kernel::spill::host::CtxRead;
    use crate::kernel::spill::{PreviewFact, SpillFact};
    use crate::kernel::test_runs::TestRunFact;
    use crate::prefetch::PrefetchFact;
    use crate::session_engine::bash_notices::{BashQuietFact, NoticeAdmission, QuietStep};
    use crate::session_engine::checkpoint_host::CheckpointFact;
    use crate::session_engine::context_edits::ContextEditFact;
    use crate::session_engine::decision::DecideFact;
    use crate::session_engine::event_bus_host::EventRequestFact;
    use crate::session_engine::rizin_usage::RizinFact;
    use crate::session_engine::rlm_host::RlmAbortOutcome;
    use crate::session_engine::runtime::ScheduleFact;
    use crate::session_engine::session_search::SessionRecallFact;
    use crate::symbol_index::SymbolFact;
    use crate::tools::kernel_cell::DelegationFact;
    use crate::tools::kernel_cell::{MaskCounts, SecretKind};
    use crate::web_read::{ReadKind, ReadOutcome};
    use crate::worktree_host::WorktreeFact;
    use pa_types::billing::{BillingMode, CostSource};
    use pa_types::control::DepthChange;
    use pa_types::events::EventSourceKind;
    use pa_types::todo::{TodoItem, TodoList, TodoStatus};

    let item = |id: &str, status| TodoItem {
        id: id.to_string(),
        text: format!("item {id}"),
        status,
        note: None,
        phase: None,
    };
    let open = TodoList {
        items: vec![
            item("1", TodoStatus::Pending),
            item("2", TodoStatus::Pending),
        ],
    };
    let done = TodoList {
        items: vec![item("1", TodoStatus::Done), item("2", TodoStatus::Done)],
    };
    counters.note_todo_change(&TodoList::default(), &open);
    counters.note_todo_change(&open, &done);
    for status in [
        QuestionStatus::Answered,
        QuestionStatus::Answered,
        QuestionStatus::Declined,
        QuestionStatus::TimedOut,
        QuestionStatus::NoUser,
        QuestionStatus::Cancelled,
    ] {
        counters.note_question(status);
    }
    for (outcome, ms) in [
        (
            ReadOutcome::Read {
                kind: ReadKind::Site,
                truncated: true,
            },
            40,
        ),
        (
            ReadOutcome::Read {
                kind: ReadKind::Pdf,
                truncated: false,
            },
            70,
        ),
        (
            ReadOutcome::Read {
                kind: ReadKind::Page,
                truncated: false,
            },
            10,
        ),
        (
            ReadOutcome::Read {
                kind: ReadKind::Page,
                truncated: false,
            },
            20,
        ),
        (ReadOutcome::Failed, 5),
    ] {
        counters.note_web_read(outcome, Duration::from_millis(ms));
    }
    for (render, pages, shaped, extracted, ms) in [
        (crate::web_crawl::Render::Http, Some(4), true, true, 80),
        (crate::web_crawl::Render::Smart, Some(2), false, true, 30),
        (crate::web_crawl::Render::Browser, None, false, false, 10),
    ] {
        counters.note_web_crawl(crate::web_crawl::CrawlOutcome {
            render,
            pages,
            elapsed: Duration::from_millis(ms),
            identity: false,
            archived: false,
            per_page: crate::web_crawl::PageWork {
                shaped,
                extracted,
                session_cookies: extracted,
                automation_calls: shaped.then_some(7),
            },
        });
    }
    for ok in [true, true, false] {
        counters.note_web_extract(crate::web_crawl::ExtractOutcome { ok });
    }
    for outcome in [
        crate::web_crawl::AutomateOutcome::Refused,
        crate::web_crawl::AutomateOutcome::Ran {
            ok: true,
            steps: 4,
            calls: 3,
        },
        crate::web_crawl::AutomateOutcome::Ran {
            ok: false,
            steps: 1,
            calls: 2,
        },
    ] {
        counters.note_web_automate(outcome);
    }
    for (operation, results, truncated, ms) in [
        (FsOperation::Grep, Some(7), true, 30),
        (FsOperation::Grep, Some(2), false, 12),
        (FsOperation::Glob, Some(11), false, 9),
        (FsOperation::Find, None, false, 55),
    ] {
        counters.note_fs_search(SearchFact {
            operation,
            results,
            truncated,
            elapsed: Duration::from_millis(ms),
            listing: results.map(|_| crate::fs_search::ListingUse::Hit),
        });
    }
    for fact in [
        EditFact::Read { lines: 120 },
        EditFact::Read { lines: 3 },
        EditFact::Applied { edits: 4 },
        EditFact::Rejected { stale: 2 },
        EditFact::Failed {
            operation: FsEditOperation::Read,
        },
        EditFact::Failed {
            operation: FsEditOperation::Edit,
        },
        EditFact::Failed {
            operation: FsEditOperation::Edit,
        },
        EditFact::Written { created: true },
        EditFact::Written { created: false },
        EditFact::Written { created: false },
        EditFact::Outlined { definitions: 7 },
        EditFact::Failed {
            operation: FsEditOperation::Write,
        },
    ] {
        counters.note_fs_edit(fact);
    }
    for fact in [
        RereadFact::Unchanged,
        RereadFact::Unchanged,
        RereadFact::Unchanged,
        RereadFact::Diff,
        RereadFact::Full,
        RereadFact::Full,
    ] {
        counters.note_reread(fact);
    }
    for fact in [
        ScheduleFact::AddedOnce,
        ScheduleFact::AddedRecurring,
        ScheduleFact::AddedRecurring,
        ScheduleFact::Listed,
        ScheduleFact::Cancelled,
        ScheduleFact::Rejected,
        ScheduleFact::Rejected,
        ScheduleFact::Rejected,
    ] {
        counters.note_repl_schedule(fact);
    }
    for fact in [
        CheckpointFact::Created,
        CheckpointFact::Created,
        CheckpointFact::Listed,
        CheckpointFact::Restored,
        CheckpointFact::RestoreDeclined,
        CheckpointFact::RestoreDisabled,
        CheckpointFact::RestoreDisabled,
        CheckpointFact::Failed,
    ] {
        counters.note_repl_checkpoint(fact);
    }
    for _ in 0..3 {
        counters.note_usage_read();
    }
    counters.note_capability("cost_limit_warning_count", 1);
    counters.note_capability("cost_limit_stop_count", 2);
    for outcome in [
        Some(RlmAbortOutcome::Aborted),
        Some(RlmAbortOutcome::Idle),
        Some(RlmAbortOutcome::Idle),
        None,
    ] {
        counters.note_rlm_abort(outcome);
    }
    counters.note_repl_reload(2);
    counters.note_repl_reload(3);
    counters.note_repl_settings_read();
    for outcome in [Some(true), Some(false), Some(false), None] {
        counters.note_kernel_mcp_login(outcome);
    }
    for fact in [
        SessionRecallFact::Searched { hits: 4 },
        SessionRecallFact::Searched { hits: 1 },
        SessionRecallFact::Read,
        SessionRecallFact::Failed,
    ] {
        counters.note_session_recall(fact);
    }
    counters.note_notification(true);
    counters.note_notification(false);
    counters.note_notification(true);
    counters.note_effort_switch(true);
    counters.note_effort_switch(false);
    counters.note_effort_switch(false);
    for fact in [
        BackgroundCellFact::Backgrounded,
        BackgroundCellFact::Backgrounded,
        BackgroundCellFact::EndedOk { ran_for: None },
        BackgroundCellFact::EndedWithError { ran_for: None },
        BackgroundCellFact::Interrupted,
    ] {
        counters.note_background_cell(fact);
    }
    for source in [
        CellWindowSource::Learned,
        CellWindowSource::ModelTimeout,
        CellWindowSource::ModelTimeout,
        CellWindowSource::Setting,
        CellWindowSource::ColdDefault,
    ] {
        counters.note_cell_window(source);
    }
    for fact in [
        CellWaitFact::Started,
        CellWaitFact::Started,
        CellWaitFact::Started,
        CellWaitFact::Met,
        CellWaitFact::TimedOut,
    ] {
        counters.note_cell_wait(fact);
    }
    for fact in [
        ConcurrencyFact::FanOut {
            tasks: 3,
            overlapped: 2,
            failed: false,
            automatic: true,
            stopped: 0,
        },
        ConcurrencyFact::FanOut {
            tasks: 4,
            overlapped: 0,
            failed: true,
            automatic: false,
            stopped: 2,
        },
        ConcurrencyFact::Parked,
        ConcurrencyFact::JobsDone { jobs: 3 },
        ConcurrencyFact::ScopedJobToldAlone,
    ] {
        counters.note_concurrency(fact);
    }
    for fact in [
        crate::session_engine::query::QueryFact::Answered,
        crate::session_engine::query::QueryFact::Answered,
        crate::session_engine::query::QueryFact::Failed,
        crate::session_engine::query::QueryFact::OtherModel,
    ] {
        counters.note_query(fact);
    }
    for fact in [
        EventWorkerFact::RanLocal,
        EventWorkerFact::RanLocal,
        EventWorkerFact::RanWeb,
        EventWorkerFact::RanWorktree,
        EventWorkerFact::PatchProduced,
        EventWorkerFact::Failed,
        EventWorkerFact::Refused,
        EventWorkerFact::Dropped,
        EventWorkerFact::Dropped,
        EventWorkerFact::CostRefused,
    ] {
        counters.note_event_worker(fact);
    }
    for fact in [
        DelegationFact::Summarized,
        DelegationFact::Summarized,
        DelegationFact::BelowThreshold,
        DelegationFact::Failed,
        DelegationFact::CostRefused,
    ] {
        counters.note_auto_delegation(fact);
    }
    counters.note_capability("rlm_task_list_child_count", 3);
    counters.note_capability("rlm_task_list_worktree_child_count", 2);
    for fact in [
        EventRequestFact::SourceDefined {
            kind: EventSourceKind::Bus,
        },
        EventRequestFact::SourceDefined {
            kind: EventSourceKind::Timer,
        },
        EventRequestFact::SourceDefined {
            kind: EventSourceKind::Watch,
        },
        EventRequestFact::SourceDefined {
            kind: EventSourceKind::Webhook,
        },
        EventRequestFact::Published { matched: 3 },
        EventRequestFact::Published { matched: 0 },
        EventRequestFact::Subscribed,
        EventRequestFact::Subscribed,
        EventRequestFact::Unsubscribed,
        EventRequestFact::Other,
        EventRequestFact::Failed,
    ] {
        counters.note_event_bus_request(fact);
    }
    for fact in [
        ReferenceLookupFact::Help,
        ReferenceLookupFact::Help,
        ReferenceLookupFact::SearchFound,
        ReferenceLookupFact::SearchMissed,
    ] {
        counters.note_reference_lookup(fact);
    }
    for fact in [
        BetterTelemetryFact::Run,
        BetterTelemetryFact::Run,
        BetterTelemetryFact::Run,
        BetterTelemetryFact::Completed,
        BetterTelemetryFact::Cancelled,
        BetterTelemetryFact::Failed,
        BetterTelemetryFact::SentAsIs,
        BetterTelemetryFact::Edited,
        BetterTelemetryFact::Edited,
        BetterTelemetryFact::Discarded,
        BetterTelemetryFact::BriefRun,
        BetterTelemetryFact::BriefRun,
        BetterTelemetryFact::BriefUnchanged,
        BetterTelemetryFact::VerificationPass,
        BetterTelemetryFact::CheckRound,
        BetterTelemetryFact::CheckRound,
        BetterTelemetryFact::CheckPassed,
        BetterTelemetryFact::CheckPassed,
        BetterTelemetryFact::CheckPassed,
        BetterTelemetryFact::CheckFailed,
    ] {
        counters.note_better(fact);
    }
    for fact in [
        SpillFact::Queued { bytes: 2 << 20 },
        SpillFact::Queued { bytes: 1_000 },
        SpillFact::NotStored,
        SpillFact::Evicted,
        SpillFact::Evicted,
    ] {
        counters.note_spill(fact);
    }
    for read in [
        CtxRead::Page,
        CtxRead::Page,
        CtxRead::Grep,
        CtxRead::Tail,
        CtxRead::Info,
        CtxRead::Info,
        CtxRead::Info,
    ] {
        counters.note_ctx_read(read);
    }
    for _ in 0..2 {
        counters.note_capability("condensed_output_count", 1);
    }
    for (failed, failures, stored) in [(0, 0, false), (3, 2, true), (1, 1, false)] {
        counters.note_test_summary(TestRunFact {
            failed,
            failures,
            stored,
        });
    }
    for (file_read, hit) in [
        (false, true),
        (false, true),
        (false, false),
        (true, true),
        (true, false),
        (true, false),
        (true, false),
    ] {
        counters.note_cache_lookup(CacheLookup { file_read, hit });
    }
    for (in_process, spawned, handed_over, unavailable) in [(4, 1, 1, 0), (2, 2, 0, 3)] {
        counters.note_shell_run(ShellRun {
            in_process,
            spawned,
            handed_over,
            unavailable,
        });
    }
    for (outcome, route) in [
        (ElevationOutcome::Approved, ConsentRoute::Uac),
        (ElevationOutcome::Approved, ConsentRoute::SudoAskpass),
        (ElevationOutcome::Declined, ConsentRoute::SudoAskpass),
        (ElevationOutcome::Unavailable, ConsentRoute::Pkexec),
        (
            ElevationOutcome::Unavailable,
            ConsentRoute::SudoNonInteractive,
        ),
        (ElevationOutcome::Approved, ConsentRoute::AlreadyElevated),
    ] {
        counters.note_elevation(ElevationRun { outcome, route });
    }
    for outcome in [
        GitGuardOutcome::Refused,
        GitGuardOutcome::Refused,
        GitGuardOutcome::Overridden,
    ] {
        counters.note_git_guard(outcome);
    }
    for (admission, jobs, step) in [
        (NoticeAdmission::Taken, 2, Some(QuietStep::First)),
        (NoticeAdmission::Taken, 1, Some(QuietStep::Second)),
        (NoticeAdmission::DroppedBusy, 1, Some(QuietStep::First)),
        (NoticeAdmission::DroppedBusy, 1, Some(QuietStep::Third)),
        (NoticeAdmission::NotTaken, 3, None),
    ] {
        counters.note_bash_quiet(BashQuietFact {
            admission,
            jobs,
            step,
        });
    }
    for outcome in [
        EditMatch::Exact,
        EditMatch::Exact,
        EditMatch::Exact,
        EditMatch::TrailingWhitespace,
        EditMatch::Indentation,
        EditMatch::Indentation,
        EditMatch::UnicodePunctuation,
        EditMatch::Unescaped,
        EditMatch::AnchorPrefix,
        EditMatch::AnchorPrefix,
        EditMatch::Ambiguous,
        EditMatch::NotFound,
        EditMatch::NotFound,
        EditMatch::NotFound,
        EditMatch::NotFound,
        EditMatch::AlreadyApplied,
        EditMatch::LineEnding,
        EditMatch::UnreadLines,
        EditMatch::UnreadLines,
        EditMatch::GeneratedRefused,
        EditMatch::Forced,
    ] {
        counters.note_edit_match(outcome);
    }
    for outcome in [
        EditCheckOutcome::Clean,
        EditCheckOutcome::Clean,
        EditCheckOutcome::Found,
        EditCheckOutcome::Late,
        EditCheckOutcome::Skipped,
        EditCheckOutcome::Skipped,
        EditCheckOutcome::Failed,
    ] {
        counters.note_edit_check(outcome);
    }
    for fact in [
        DecideFact::Decided,
        DecideFact::Decided,
        DecideFact::Limited,
        DecideFact::Failed,
        DecideFact::Failed,
        DecideFact::Failed,
    ] {
        counters.note_decision(fact);
    }
    for fact in [
        ContextEditFact::Dropped(2),
        ContextEditFact::Restored(1),
        ContextEditFact::Noted(1),
        ContextEditFact::Refused,
    ] {
        counters.note_context_edit(fact);
    }
    for (form, result) in [
        (
            crate::kernel::mcp_calls::McpCallForm::Namespace,
            crate::kernel::mcp_calls::McpResultForm::Transformed,
        ),
        (
            crate::kernel::mcp_calls::McpCallForm::Namespace,
            crate::kernel::mcp_calls::McpResultForm::AsReturned,
        ),
        (
            crate::kernel::mcp_calls::McpCallForm::McpCall,
            crate::kernel::mcp_calls::McpResultForm::AsReturned,
        ),
        (
            crate::kernel::mcp_calls::McpCallForm::ResourceUpdate,
            crate::kernel::mcp_calls::McpResultForm::AsReturned,
        ),
        (
            crate::kernel::mcp_calls::McpCallForm::SharedJoin,
            crate::kernel::mcp_calls::McpResultForm::AsReturned,
        ),
    ] {
        counters.note_mcp_call(form, result);
    }
    counters.note_capability("mcp_prompt_listed_server_count", 3);
    counters.note_capability("mcp_cua_driver_use_count", 1);
    // Two PDF pages attached as PNG, one of them fitted.
    counters.note_capability("image_attached_png_count", 2);
    counters.note_capability("image_resized_count", 1);
    counters.note_capability("image_pdf_page_count", 2);
    // A cell stopped by its step budget, and two changes of the budget.
    counters.note_capability("cell_step_budget_exhausted_count", 1);
    counters.note_capability("cell_step_budget_changed_count", 2);
    for fact in [
        WorktreeFact::Created,
        WorktreeFact::Created,
        WorktreeFact::Created,
        WorktreeFact::Diffed,
        WorktreeFact::Merged,
        WorktreeFact::Branched,
        WorktreeFact::Branched,
        WorktreeFact::Conflicted,
        WorktreeFact::Removed,
        WorktreeFact::Failed,
        WorktreeFact::Failed,
        WorktreeFact::Failed,
        WorktreeFact::Failed,
    ] {
        counters.note_worktree(fact);
    }
    for fact in [
        RizinFact::Open,
        RizinFact::Open,
        RizinFact::DebugOpen,
        RizinFact::Command,
        RizinFact::Command,
        RizinFact::Command,
        RizinFact::JsonCommand,
        RizinFact::JsonCommand,
        RizinFact::Interrupted,
        RizinFact::Died,
        RizinFact::NotInstalled,
        RizinFact::NotInstalled,
    ] {
        counters.note_rizin(fact);
    }
    for refusal in [
        CallRefusal::UnknownOption,
        CallRefusal::UnknownOption,
        CallRefusal::UnknownOption,
        CallRefusal::RepeatedOption,
        CallRefusal::OptionWithoutValue,
        CallRefusal::OptionWithoutValue,
        CallRefusal::Arity,
        CallRefusal::Arity,
        CallRefusal::Arity,
        CallRefusal::Arity,
        CallRefusal::ToolArgument,
        CallRefusal::ToolArgument,
    ] {
        counters.note_call_refusal(refusal);
    }
    for (definitions, references, partial) in [(2, 5, true), (1, 0, false), (0, 7, false)] {
        counters.note_symbol_query(SymbolFact {
            definitions,
            references,
            partial,
        });
    }
    for change in [
        DepthChange::Raised,
        DepthChange::Raised,
        DepthChange::Lowered,
        DepthChange::Unchanged,
    ] {
        counters.note_rlm_depth(change);
    }
    for _ in 0..3 {
        counters.note_scaled_brief();
    }
    counters.note_capability("rlm_collect_waiting_on_you_count", 2);
    for (approaches, passed, winner) in [(3, 2, true), (2, 0, false), (4, 1, true)] {
        counters.note_hypotheses(HypothesesRun {
            approaches,
            passed,
            winner,
        });
    }
    for (issued, used, unused, skipped) in [(3, 0, 0, false), (0, 1, 2, true), (2, 0, 0, false)] {
        counters.note_prefetch(PrefetchFact {
            issued,
            used,
            unused,
            skipped,
        });
    }
    // A `output-*` read before the first preview is not a follow-up; the two after it are.
    counters.note_preview_followup();
    for (kept_lines, dropped_lines, repeats_collapsed, noise_lines, patterns_learned) in
        [(10, 1, 1, 11, 2), (7, 30, 4, 0, 0)]
    {
        counters.note_preview(PreviewFact {
            kept_lines,
            dropped_lines,
            repeats_collapsed,
            noise_lines,
            patterns_learned,
        });
    }
    counters.note_preview_followup();
    counters.note_preview_followup();
    // The events no manifest claims, emitted among the capability events: they keep their own
    // counter structs, and the move must leave their bytes alone too.
    for fact in [
        GoalTelemetryFact::CheckRun,
        GoalTelemetryFact::CheckRun,
        GoalTelemetryFact::CheckRun,
        GoalTelemetryFact::CheckFailed,
        GoalTelemetryFact::CheckSkipped,
        GoalTelemetryFact::JudgeCall,
        GoalTelemetryFact::JudgeCall,
        GoalTelemetryFact::JudgeNotMet,
        GoalTelemetryFact::TokenBudgetStop,
        GoalTelemetryFact::CostBudgetStop,
    ] {
        counters.note_goal(fact);
    }
    counters.note_responses_transport(pa_ai::responses_transport::ResponsesTransportCounts {
        websocket_requests: 4,
        delta_requests: 3,
        full_context_requests: 1,
        sse_fallbacks: 2,
        ..Default::default()
    });
    counters.note_endpoint_discovery(pa_ai::responses_transport::DiscoveryCounts {
        probes: 5,
        found_responses: 2,
        found_websocket: 1,
        upgrades: 1,
        demotions: 3,
    });
    for (failed_commands, locations, skipped, timed_out) in
        [(1, 3, 0, false), (0, 0, 2, true), (2, 1, 1, false)]
    {
        counters.note_error_enrichment(EnrichmentFact {
            failed_commands,
            locations,
            skipped,
            timed_out,
        });
    }
    for mode in [
        BillingMode::PayAsYouGo {
            source: CostSource::Catalog,
        },
        BillingMode::Plan {
            provider_quota: true,
        },
        BillingMode::Plan {
            provider_quota: false,
        },
        BillingMode::FlatRate,
        BillingMode::Free,
        BillingMode::Free,
        BillingMode::Free,
        BillingMode::Unknown,
    ] {
        counters.note_billing_mode(mode);
    }
    counters.note_agent_message_refusals(
        crate::session_engine::agent_messaging::AgentMessageRefusals {
            throttled: 3,
            wake_refused: 1,
        },
    );
    counters.note_agent_message_refusals(
        crate::session_engine::agent_messaging::AgentMessageRefusals {
            throttled: 0,
            wake_refused: 4,
        },
    );
    for outcome in [
        "message",
        "message",
        "timeout",
        "cycle",
        "no_sender",
        "no_sender",
    ] {
        counters.note_agent_message_wait(outcome);
    }
    for kinds in [
        &[(SecretKind::Env, 2), (SecretKind::Github, 1)][..],
        &[(SecretKind::Credential, 1), (SecretKind::Jwt, 3)][..],
    ] {
        let mut counts = MaskCounts::default();
        for (kind, count) in kinds {
            counts.add(*kind, *count);
        }
        counters.note_secret_masks(&counts);
    }
}

/// Each emitted event's own properties, serialized in emission order: the platform base every
/// event carries and the session id are stripped. `agent session ended` is left out (its run
/// totals are not this test's subject).
fn event_payloads(mock: &MockSink) -> BTreeMap<String, String> {
    let base = pa_telemetry::base_properties("interactive");
    mock.events()
        .iter()
        .filter(|event| event.name != "agent session ended")
        .map(|event| {
            let mut properties = serde_json::to_value(&event.properties)
                .expect("properties serialize")
                .as_object()
                .expect("an object")
                .clone();
            for (key, _) in base.iter() {
                properties.shift_remove(key);
            }
            properties.shift_remove("session_id");
            (
                event.name.clone(),
                serde_json::to_string(&properties).expect("serialize"),
            )
        })
        .collect()
}

#[tokio::test]
async fn capability_events_stay_byte_identical() {
    let fixture = fixture();
    let counters = Arc::new(SessionCounters::default());
    let mut telemetry = SessionTelemetry::detached(
        fixture.client.clone(),
        fixture.state.clone(),
        "interactive".to_string(),
    );
    telemetry.counters = Arc::clone(&counters);
    drive(&counters);
    telemetry.end().await.unwrap();
    // The daemon's own event for a contained session crash: no session emits it.
    track_session_crashed(&fixture.client, "panic");
    fixture.client.flush().await.unwrap();
    let actual = event_payloads(&fixture.mock);
    let expected: BTreeMap<String, String> = EXPECTED
        .iter()
        .map(|(name, payload)| ((*name).to_string(), (*payload).to_string()))
        .collect();
    assert_eq!(actual, expected);
}

/// Captured from the per-feature counter structs (the pre-refactor emission: this test run
/// against the Scheme-kernel branch's counters, before the generic counter replaced them).
const EXPECTED: &[(&str, &str)] = &[
    (
        "agent attached images",
        r#"{"image_attached_original_count":0,"image_attached_png_count":2,"image_attached_jpeg_count":0,"image_resized_count":1,"image_cropped_count":0,"image_padded_count":0,"image_pdf_page_count":2,"image_evicted_count":0,"image_ask_count":0,"image_described_count":0}"#,
    ),
    (
        "agent bash quiet",
        r#"{"bash_quiet_delivered_count":2,"bash_quiet_dropped_busy_count":2,"bash_quiet_job_count":8,"bash_quiet_step_1_count":2,"bash_quiet_step_2_count":1,"bash_quiet_step_3_count":1}"#,
    ),
    (
        "agent builtin shell",
        r#"{"builtin_shell_command_count":2,"builtin_shell_in_process_count":6,"builtin_shell_spawned_count":3,"builtin_shell_handed_over_count":1,"builtin_shell_unavailable_count":3}"#,
    ),
    (
        "agent elevated commands",
        r#"{"elevated_command_count":6,"elevated_approved_count":3,"elevated_declined_count":1,"elevated_unavailable_count":2,"elevated_uac_count":1,"elevated_sudo_askpass_count":2,"elevated_pkexec_count":1,"elevated_sudo_noninteractive_count":1,"elevated_already_elevated_count":1,"git_guard_refused_count":2,"git_guard_overridden_count":1}"#,
    ),
    (
        "agent better prompt",
        r#"{"better_run_count":3,"better_completed_count":1,"better_cancelled_count":1,"better_failed_count":1,"better_sent_as_is_count":1,"better_edited_count":2,"better_discarded_count":1,"better_brief_run_count":2,"better_brief_unchanged_count":1,"better_verification_pass_count":1,"better_check_round_count":2,"better_check_passed_count":3,"better_check_failed_count":1}"#,
    ),
    (
        "agent billing modes",
        r#"{"billing_pay_as_you_go_count":1,"billing_plan_count":2,"billing_flat_rate_count":1,"billing_free_count":3,"billing_unknown_count":1}"#,
    ),
    (
        "agent context edits",
        r#"{"context_edit_drop_count":2,"context_edit_restore_count":1,"context_edit_note_count":1,"context_edit_refused_count":1}"#,
    ),
    (
        "agent context paging",
        r#"{"spill_count":2,"spill_not_stored_count":1,"spill_evicted_count":2,"ctx_page_count":2,"ctx_grep_count":1,"ctx_tail_count":1,"ctx_info_count":3,"spill_bytes_bucket":"lt_16mb"}"#,
    ),
    (
        "agent edit checks",
        r#"{"edit_check_run_count":4,"edit_check_found_count":1,"edit_check_late_count":1,"edit_check_skipped_count":2,"edit_check_failed_count":1}"#,
    ),
    (
        "agent edit matches",
        r#"{"edit_exact_count":3,"edit_trailing_whitespace_count":1,"edit_indentation_count":2,"edit_unicode_punctuation_count":1,"edit_unescaped_count":1,"edit_anchor_prefix_refused_count":2,"edit_ambiguous_count":1,"edit_not_found_count":4,"edit_already_applied_count":1,"edit_line_ending_count":1,"edit_unread_lines_warned_count":2,"edit_generated_refused_count":1,"edit_forced_count":1}"#,
    ),
    (
        "agent endpoint discovery",
        r#"{"endpoint_probe_count":5,"endpoint_found_responses_count":2,"endpoint_found_websocket_count":1,"endpoint_upgrade_count":1,"endpoint_demotion_count":3}"#,
    ),
    (
        "agent error enrichment",
        r#"{"error_enrichment_count":2,"error_location_count":4,"error_location_skipped_count":3,"error_enrichment_timeout_count":1,"error_failed_command_count":3}"#,
    ),
    (
        "agent fs edit",
        r#"{"fs_read_count":2,"fs_read_line_count":123,"fs_read_failed_count":1,"fs_edit_count":1,"fs_edit_op_count":4,"fs_edit_rejected_count":1,"fs_edit_stale_anchor_count":2,"fs_edit_failed_count":2,"fs_write_count":3,"fs_write_created_count":1,"fs_write_failed_count":1,"fs_outline_count":1,"fs_outline_definition_count":7}"#,
    ),
    (
        "agent fs rereads",
        r#"{"fs_reread_unchanged_count":3,"fs_reread_diff_count":1,"fs_reread_full_count":2}"#,
    ),
    (
        "agent fs search",
        r#"{"fs_grep_count":2,"fs_glob_count":1,"fs_find_count":1,"fs_search_failed_count":1,"fs_search_truncated_count":1,"fs_search_result_count":20,"fs_search_max_ms":55,"fs_listing_cache_hit_count":3,"fs_listing_cache_miss_count":0}"#,
    ),
    (
        "agent goal verification",
        r#"{"goal_check_run_count":3,"goal_check_failed_count":1,"goal_check_skipped_count":1,"goal_judge_call_count":2,"goal_judge_not_met_count":1,"goal_token_budget_stop_count":1,"goal_cost_budget_stop_count":1}"#,
    ),
    (
        "agent kernel call refusals",
        r#"{"call_refused_unknown_option_count":3,"call_refused_repeated_option_count":1,"call_refused_option_without_value_count":2,"call_refused_arity_count":4,"call_refused_tool_argument_count":2}"#,
    ),
    (
        "agent rlm task lists",
        r#"{"rlm_task_list_child_count":3,"rlm_task_list_worktree_child_count":2,"rlm_fan_out_kernel_build_count":0}"#,
    ),
    (
        "agent repl query",
        r#"{"query_count":2,"query_failed_count":1,"query_model_count":1}"#,
    ),
    (
        "agent auto delegations",
        r#"{"auto_delegation_summary_count":2,"auto_delegation_below_threshold_count":1,"auto_delegation_failed_count":1,"auto_delegation_cost_refused_count":1}"#,
    ),
    (
        "agent event workers",
        r#"{"event_worker_local_run_count":2,"event_worker_web_run_count":1,"event_worker_worktree_run_count":1,"event_worker_patch_count":1,"event_worker_failed_count":1,"event_worker_refused_count":1,"event_worker_dropped_count":2,"event_worker_cost_refused_count":1}"#,
    ),
    (
        "agent kernel concurrency",
        r#"{"fan_out_count":2,"fan_out_task_count":7,"fan_out_overlapped_count":2,"fan_out_failed_count":1,"fan_out_automatic_count":1,"fan_out_stopped_task_count":2,"cell_parked_count":1,"jobs_done_notice_count":1,"jobs_done_job_count":3,"scoped_job_own_notice_count":1,"cell_early_start_count":0}"#,
    ),
    (
        "agent kernel waits",
        r#"{"wait_until_count":3,"wait_until_met_count":1,"wait_until_timed_out_count":1}"#,
    ),
    (
        "agent kernel events",
        r#"{"event_source_define_count":4,"event_source_define_timer_count":1,"event_source_define_watch_count":1,"event_source_define_webhook_count":1,"event_publish_count":2,"event_publish_matched_count":3,"event_subscribe_count":2,"event_unsubscribe_count":1,"event_request_failed_count":1}"#,
    ),
    (
        "agent kernel reference lookups",
        r#"{"api_help_count":2,"api_search_count":2,"api_search_miss_count":1}"#,
    ),
    (
        "agent kernel step budget",
        r#"{"cell_step_budget_exhausted_count":1,"cell_step_budget_changed_count":2}"#,
    ),
    (
        "agent kernel login and recall",
        r#"{"kernel_mcp_login_count":1,"kernel_mcp_login_failed_count":2,"kernel_mcp_login_unavailable_count":1,"session_search_count":2,"session_search_hit_count":5,"session_search_read_count":1,"session_search_failed_count":1}"#,
    ),
    (
        "agent mcp calls",
        r#"{"mcp_namespace_call_count":2,"mcp_call_count":1,"mcp_prompt_listed_server_count":3,"mcp_cua_driver_use_count":1,"mcp_result_transformed_count":1,"mcp_resource_update_count":1,"mcp_shared_join_count":1}"#,
    ),
    (
        "agent message waits",
        r#"{"agent_message_wait_message_count":2,"agent_message_wait_timeout_count":1,"agent_message_wait_cycle_count":1,"agent_message_wait_no_sender_count":2}"#,
    ),
    (
        "agent messages",
        r#"{"agent_message_throttled_count":3,"agent_message_wake_refused_count":5}"#,
    ),
    (
        "agent prefetch",
        r#"{"prefetch_read_count":3,"prefetch_issued_count":5,"prefetch_used_count":1,"prefetch_unused_count":2,"prefetch_skipped_count":1}"#,
    ),
    (
        "agent previews",
        r#"{"preview_count":2,"preview_kept_line_count":17,"preview_dropped_line_count":31,"preview_repeat_collapsed_count":5,"preview_noise_line_count":11,"preview_noise_pattern_learned_count":2,"preview_followup_read_count":2}"#,
    ),
    (
        "agent secret masking",
        r#"{"secret_masked_result_count":2,"secret_masked_credential_count":1,"secret_masked_private_key_count":0,"secret_masked_aws_count":0,"secret_masked_github_count":1,"secret_masked_api_key_count":0,"secret_masked_slack_count":0,"secret_masked_google_count":0,"secret_masked_jwt_count":3,"secret_masked_env_count":2}"#,
    ),
    (
        "agent readonly cache",
        r#"{"readonly_cache_hit_count":2,"readonly_cache_miss_count":1,"readonly_cache_fs_read_hit_count":1,"readonly_cache_fs_read_miss_count":3}"#,
    ),
    (
        "agent repl background cells",
        r#"{"cell_backgrounded_count":2,"cell_background_ok_count":1,"cell_background_error_count":1,"cell_background_interrupted_count":1,"cell_window_learned_count":1,"cell_window_timeout_count":2,"cell_window_setting_count":1,"cell_window_default_count":1}"#,
    ),
    (
        "agent repl checkpoint",
        r#"{"checkpoint_created_count":2,"checkpoint_list_count":1,"checkpoint_restored_count":1,"checkpoint_restore_declined_count":1,"checkpoint_restore_disabled_count":2,"checkpoint_failed_count":1}"#,
    ),
    (
        "agent repl decide",
        r#"{"decide_count":2,"decide_limited_count":1,"decide_failed_count":3}"#,
    ),
    (
        "agent repl hypotheses",
        r#"{"hypotheses_run_count":3,"hypotheses_approach_count":9,"hypotheses_passed_count":3,"hypotheses_no_winner_count":1}"#,
    ),
    (
        "agent repl notify",
        r#"{"notify_count":3,"notify_undelivered_count":1,"effort_set_count":1,"effort_refused_count":2}"#,
    ),
    (
        "agent repl reload",
        r#"{"repl_reload_count":2,"repl_reload_skills_added_count":5,"repl_settings_get_count":1}"#,
    ),
    (
        "agent repl rizin",
        r#"{"rizin_open_count":2,"rizin_debug_open_count":1,"rizin_command_count":3,"rizin_json_command_count":2,"rizin_interrupted_count":1,"rizin_died_count":1,"rizin_not_installed_count":2}"#,
    ),
    (
        "agent repl schedule",
        r#"{"schedule_once_added_count":1,"schedule_recurring_added_count":2,"schedule_list_count":1,"schedule_cancelled_count":1,"schedule_rejected_count":3}"#,
    ),
    (
        "agent responses transport",
        r#"{"responses_websocket_request_count":4,"responses_delta_request_count":3,"responses_full_context_request_count":1,"responses_sse_fallback_count":2,"responses_stale_continuation_retry_count":0,"responses_auto_websocket_count":0,"responses_auto_sse_one_shot_count":0,"responses_auto_sse_no_websocket_wire_count":0,"responses_auto_sse_unsupported_count":0,"responses_auto_sse_demoted_count":0,"responses_probe_count":0,"responses_probe_failed_count":0,"responses_websocket_without_wire_count":0}"#,
    ),
    (
        "agent rlm child abort",
        r#"{"rlm_abort_aborted_count":1,"rlm_abort_idle_count":2,"rlm_abort_failed_count":1}"#,
    ),
    (
        "agent rlm collect waits",
        r#"{"rlm_collect_waiting_on_you_count":2}"#,
    ),
    (
        "agent rlm delegation depth",
        r#"{"rlm_depth_raised_count":2,"rlm_depth_lowered_count":1,"rlm_depth_scaled_brief_count":3}"#,
    ),
    (
        "agent symbol index",
        r#"{"symbol_query_count":3,"symbol_query_partial_count":1,"symbol_definition_count":3,"symbol_reference_count":12}"#,
    ),
    (
        "agent test summaries",
        r#"{"test_summary_count":3,"test_summary_failing_count":2,"test_summary_failed_test_count":4,"test_summary_failure_handle_count":3,"test_summary_stored_count":1}"#,
    ),
    ("agent condensed outputs", r#"{"condensed_output_count":2}"#),
    (
        "agent todos and questions",
        r#"{"todo_list_set_count":1,"todo_item_done_count":2,"todo_reminder_count":0,"todo_set_after_reminder_count":0,"multi_cell_turn_count":0,"todo_item_dropped_count":0,"todo_turn_end_reminder_count":0,"todo_turn_end_continue_count":0,"todo_turn_end_reminder_headless_count":0,"todo_turn_end_continue_headless_count":0,"question_asked_count":6,"question_answered_count":2,"question_declined_count":1,"question_timed_out_count":1,"question_no_user_count":1,"question_cancelled_count":1,"question_interrupted_count":0,"question_item_count":0,"question_note_count":0,"question_note_image_count":0,"question_timed_out_note_image_count":0,"question_note_image_described_count":0}"#,
    ),
    (
        "agent usage reads",
        r#"{"usage_read_count":3,"cost_limit_warning_count":1,"cost_limit_stop_count":2}"#,
    ),
    (
        "agent web reads",
        r#"{"web_read_count":5,"web_read_failed_count":1,"web_read_site_count":1,"web_read_pdf_count":1,"web_read_page_count":2,"web_read_transformed_count":0,"web_read_truncated_count":1,"web_read_max_ms":70}"#,
    ),
    (
        "agent web crawls",
        r#"{"web_crawl_count":3,"web_crawl_failed_count":1,"web_crawl_plain_count":1,"web_crawl_rendered_count":1,"web_crawl_smart_count":1,"web_crawl_page_count":6,"web_crawl_identity_count":0,"web_crawl_warc_count":0,"web_crawl_transformed_count":1,"web_crawl_extract_count":2,"web_crawl_session_cookie_count":2,"web_crawl_automate_count":1,"web_crawl_automate_model_call_count":7,"web_crawl_max_ms":80,"web_screenshot_count":0,"web_pdf_count":0,"web_screenshot_marked_count":0,"web_capture_failed_count":0,"web_capture_session_cookie_count":0,"web_extract_count":3,"web_extract_failed_count":1,"web_automate_count":2,"web_automate_failed_count":1,"web_automate_refused_count":1,"web_automate_step_count":5,"web_automate_model_call_count":5}"#,
    ),
    (
        "agent worktrees",
        r#"{"worktree_created_count":3,"worktree_diff_count":1,"worktree_merged_count":1,"worktree_branched_count":2,"worktree_conflict_count":1,"worktree_removed_count":1,"worktree_failed_count":4}"#,
    ),
    (
        "daemon event",
        r#"{"kind":"session_crashed","source":"panic","count":1}"#,
    ),
];
