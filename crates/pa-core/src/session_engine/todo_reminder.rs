//! The todo reminder: a hidden `[todo-reminder]` row the model reads ahead of its next request
//! when a run's work has outgrown its todo list. The prompt asks for a list on work with 3+
//! steps, updated inside the cells that do the work (`usage.md`); this is the nudge when that
//! did not happen:
//!
//! - **No list.** The run has run [`NO_LIST_CELLS`] `eval` cells, the list holds no open item,
//!   and the run has not changed it.
//! - **A stale list.** The list holds open items (`pending` or `in_progress`) and
//!   [`STALE_CELLS`] cells in a row have not changed it.
//!
//! Each stale stretch is told once: a list change starts a new stretch, and so does a new run.
//! With `todoEager: always` a run is told of a missing list after its first cell.
//! The cells are counted as they finish (the session's after-tool-call hook), against the hub's
//! list, never by re-reading the transcript; the row is steered onto the agent, so the loop
//! appends it after the cell's result, like a nested context file
//! (`super::nested_context`). It is `display: false`: the user's chat and the attach window never
//! show it, and the model reads it as a user turn (`super::messages::convert_to_llm`).
//!
//! The cell reminders above are only where a user watches the list ([`Audience::Watched`]): a
//! root session (a subagent's list has no user) whose interaction hub has a surface (a headless
//! run's has none, and its `ask` answers `no_user`).
//!
//! **At the turn's end.** A turn that ends with open items gets a hidden row listing them, and
//! the run goes on ([`SessionEngine::todo_turn_end_reminder`], called from the embedding's
//! natural-turn-end continuation hook), at most `todoRemindersMax` (3) times per prompt. This
//! one is every session's, watched or not: a print, json or RPC run, a runtime-daemon session
//! with no client attached, and a subagent, whose reminder continues its own run. It is
//! skipped when the reply asks the user something ([`asks_the_user`]), while background work
//! or subagents will wake the session, when the goal's or the spending budget is spent, after an
//! interrupted or failed turn, and while an earlier reminder still waits for a cell.
//!
//! Neither is sent in a turn its call policy does not let ask the user (an untrusted turn, or a
//! worker whose reach leaves the user out).

use std::fmt::Write as _;
use std::sync::{Arc, Mutex, OnceLock, PoisonError, Weak};

use pa_agent::agent::Agent;
use pa_agent::agent_loop::AfterToolCallFn;
use pa_agent::types::{AgentEvent, AgentMessage, AssistantMessage, StopReason};
use pa_types::ai::UserContent;
use pa_types::goal::GoalStatus;
use pa_types::session::CustomMessage;
use pa_types::todo::TodoList;
use serde_json::{json, Value};

use super::cost_limits::CostGate;
use super::engine::SessionEngine;
use super::telemetry::SessionCounters;
use super::{session_message_to_loop, SessionAgentMessage};
use crate::interaction::InteractionHub;
use crate::kernel::call_policy::{CallKind, CallPolicy};
use crate::settings::TodoEagerSetting;

/// The row's custom type.
pub(crate) const TODO_REMINDER_CUSTOM_TYPE: &str = "todo_reminder";

/// Cells in one run without an open list at which the run is told to set one; also the cells
/// that make a run count as multi-step work (`multi_cell_turn_count`).
const NO_LIST_CELLS: u32 = 4;

/// Cells in a row without a change to a list with open items at which the run is told to update
/// it.
const STALE_CELLS: u32 = 6;

/// The todo settings a session's reminder runs on, read as it opens.
#[derive(Debug, Clone, Copy)]
pub(crate) struct TodoSettings {
    /// The most turn-end reminders one prompt gets (`todoRemindersMax`; 0 when `todoReminders`
    /// is off).
    pub(crate) turn_end_max: u32,
    /// `todoEager`.
    pub(crate) eager: TodoEagerSetting,
}

/// Why the run is told.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Reminder {
    NoList,
    Stale,
}

impl Reminder {
    fn text(self) -> &'static str {
        match self {
            Self::NoList => {
                "[todo-reminder]\n\nThis task has run several cells without a todo list. If it has 3 or more steps, set the list in your next cell, together with the work."
            }
            Self::Stale => {
                "[todo-reminder]\n\nYour todo list has open items and has not changed for several cells. Update it in your next cell, together with the work (`merge: #t`)."
            }
        }
    }

    fn as_str(self) -> &'static str {
        match self {
            Self::NoList => "no_list",
            Self::Stale => "stale",
        }
    }
}

/// One run's cells, as they bear on the reminder.
#[derive(Debug)]
struct Stretch {
    /// The cells a run without a list may run before it is told ([`NO_LIST_CELLS`], or 1 under
    /// `todoEager: always`).
    no_list_cells: u32,
    /// The run's cells.
    run_cells: u32,
    /// Cells in a row since the list last changed.
    stale_cells: u32,
    /// The list as the last cell left it.
    list: TodoList,
    /// Whether the list changed during this run.
    changed_this_run: bool,
    /// Whether this stretch was told.
    told: bool,
    /// Whether a reminder waits for the list change it asked for.
    awaiting_change: bool,
}

/// What one finished cell calls for.
#[derive(Debug, Default, PartialEq, Eq)]
struct CellOutcome {
    reminder: Option<Reminder>,
    /// The run just reached [`NO_LIST_CELLS`] cells.
    multi_cell_turn: bool,
    /// The cell changed the list after a reminder asked for it.
    changed_after_reminder: bool,
}

impl Default for Stretch {
    fn default() -> Self {
        Self {
            no_list_cells: NO_LIST_CELLS,
            run_cells: 0,
            stale_cells: 0,
            list: TodoList::default(),
            changed_this_run: false,
            told: false,
            awaiting_change: false,
        }
    }
}

impl Stretch {
    /// A run starts over `list`.
    fn run_started(&mut self, list: TodoList, eager: TodoEagerSetting) {
        *self = Self {
            list,
            no_list_cells: match eager {
                TodoEagerSetting::Always => 1,
                TodoEagerSetting::Default | TodoEagerSetting::Preferred => NO_LIST_CELLS,
            },
            ..Self::default()
        };
    }

    /// A cell finished, leaving `list`.
    fn cell(&mut self, list: &TodoList) -> CellOutcome {
        self.run_cells = self.run_cells.saturating_add(1);
        let mut outcome = CellOutcome {
            multi_cell_turn: self.run_cells == NO_LIST_CELLS,
            ..CellOutcome::default()
        };
        if *list == self.list {
            self.stale_cells = self.stale_cells.saturating_add(1);
        } else {
            self.list = list.clone();
            self.stale_cells = 0;
            self.changed_this_run = true;
            self.told = false;
            outcome.changed_after_reminder = std::mem::take(&mut self.awaiting_change);
        }
        let owed = if list.open_items().next().is_some() {
            (self.stale_cells >= STALE_CELLS).then_some(Reminder::Stale)
        } else {
            (self.run_cells >= self.no_list_cells && !self.changed_this_run)
                .then_some(Reminder::NoList)
        };
        if !self.told {
            if let Some(reminder) = owed {
                self.told = true;
                self.awaiting_change = true;
                outcome.reminder = Some(reminder);
            }
        }
        outcome
    }
}

/// One prompt's turn-end reminders.
#[derive(Debug, Default)]
struct TurnEnd {
    /// The reminders this prompt was sent.
    told: u32,
    /// A reminder was sent and no cell has run since.
    awaiting_progress: bool,
}

/// What the embedding knows of a turn's end beyond the session's own state.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TurnEndWake {
    /// Subagent work, a queued row or a background job will wake the session.
    Pending,
    /// Nothing outside the session will wake it.
    Idle,
}

/// The facts a turn-end reminder is decided on.
struct TurnEndFacts<'a> {
    message: &'a AssistantMessage,
    wake: TurnEndWake,
    /// The goal's token budget or a spending cap is spent.
    budget_spent: bool,
}

/// Whether a user watches a session's todo list.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Audience {
    /// A root session whose hub has a surface: told of its list cell by cell and at a turn's end.
    Watched,
    /// A headless run or a subagent: told only at a turn's end, and counted apart
    /// (`todo_turn_end_*_headless_count`).
    Unwatched,
}

/// One session's todo reminder (see the module docs).
pub(crate) struct TodoReminder {
    hub: Arc<InteractionHub>,
    audience: Audience,
    policy: Option<Arc<dyn CallPolicy>>,
    counters: Arc<SessionCounters>,
    settings: TodoSettings,
    cost: CostGate,
    /// The agent the rows steer onto; weak so the agent's own hook does not keep it alive.
    agent: OnceLock<Weak<Agent>>,
    stretch: Mutex<Stretch>,
    turn_end: Mutex<TurnEnd>,
}

impl TodoReminder {
    /// The reminder of a session at RLM `depth` whose list is `hub`'s and whose calls `policy`
    /// admits: a user watches the list of a root session whose hub has a surface.
    pub(crate) fn for_session(
        depth: u32,
        hub: &Arc<InteractionHub>,
        policy: Option<Arc<dyn CallPolicy>>,
        counters: Arc<SessionCounters>,
        settings: TodoSettings,
        cost: CostGate,
    ) -> Arc<Self> {
        Arc::new(Self {
            hub: Arc::clone(hub),
            audience: if depth == 0 && hub.has_surface() {
                Audience::Watched
            } else {
                Audience::Unwatched
            },
            policy,
            counters,
            settings,
            cost,
            agent: OnceLock::new(),
            stretch: Mutex::default(),
            turn_end: Mutex::default(),
        })
    }

    /// Bind the agent the rows steer onto, and start a stretch with each of its runs.
    pub(crate) async fn bind(self: &Arc<Self>, agent: &Arc<Agent>) {
        let _ = self.agent.set(Arc::downgrade(agent));
        let reminder = Arc::clone(self);
        agent
            .subscribe(move |event, _signal| {
                if matches!(event, AgentEvent::AgentStart) {
                    let list = reminder.hub.todos();
                    reminder
                        .stretch()
                        .run_started(list, reminder.settings.eager);
                    *reminder.turn_end() = TurnEnd::default();
                }
                Box::pin(async { Ok(()) })
            })
            .await;
    }

    /// The session's tool hook: `next` runs after this one has steered the row a finished `eval`
    /// cell calls for.
    pub(crate) fn after_tool_call(
        self: &Arc<Self>,
        next: Option<AfterToolCallFn>,
    ) -> AfterToolCallFn {
        let reminder = Arc::clone(self);
        Arc::new(move |call, signal| {
            if pa_types::ai::is_kernel_tool_name(&call.tool_call.name) {
                if let Some(row) = reminder.cell_finished(&reminder.hub.todos()) {
                    if let Some(agent) = reminder.agent.get().and_then(Weak::upgrade) {
                        agent.steer(row);
                    }
                }
            }
            match &next {
                Some(next) => next(call, signal),
                None => Box::pin(async { Ok(None) }),
            }
        })
    }

    /// Count an `eval` cell that finished leaving `list`: the row to steer when it left a watched
    /// run owing a reminder. A turn that may not ask the user (an untrusted one) is neither
    /// counted nor told, and an unwatched run's cell only answers a turn-end reminder.
    pub(super) fn cell_finished(&self, list: &TodoList) -> Option<AgentMessage> {
        if !self.may_ask() {
            return None;
        }
        let continued = std::mem::take(&mut self.turn_end().awaiting_progress);
        let outcome = match self.audience {
            Audience::Watched => self.stretch().cell(list),
            Audience::Unwatched => CellOutcome::default(),
        };
        for (property, counted) in [
            ("multi_cell_turn_count", outcome.multi_cell_turn),
            (
                "todo_set_after_reminder_count",
                outcome.changed_after_reminder,
            ),
            ("todo_reminder_count", outcome.reminder.is_some()),
            ("todo_turn_end_continue_count", continued),
            (
                "todo_turn_end_continue_headless_count",
                continued && self.audience == Audience::Unwatched,
            ),
        ] {
            if counted {
                self.counters.note_capability(property, 1);
            }
        }
        let reminder = outcome.reminder?;
        session_message_to_loop(&SessionAgentMessage::Custom(CustomMessage {
            custom_type: TODO_REMINDER_CUSTOM_TYPE.to_string(),
            content: UserContent::Text(reminder.text().to_string()),
            display: false,
            details: Some(json!({ "reason": reminder.as_str() })),
            timestamp: crate::autonomous::now_millis(),
            rest: serde_json::Map::default(),
        }))
    }

    /// The row that reminds a turn which ended with open items of them, so the run goes on;
    /// `None` when the turn's end is left alone (see the module docs).
    fn turn_ended(&self, facts: &TurnEndFacts<'_>) -> Option<AgentMessage> {
        let max = self.settings.turn_end_max;
        if max == 0 || !self.may_ask() {
            return None;
        }
        let list = self.hub.todos();
        let open = list.open_items().count();
        let mut turn_end = self.turn_end();
        if open == 0 {
            *turn_end = TurnEnd::default();
            return None;
        }
        let skipped = turn_end.told >= max
            || turn_end.awaiting_progress
            || facts.message.stop_reason != StopReason::Stop
            || facts.wake == TurnEndWake::Pending
            || facts.budget_spent
            || asks_the_user(&super::side_question::assistant_text(facts.message));
        if skipped {
            return None;
        }
        turn_end.told += 1;
        turn_end.awaiting_progress = true;
        let attempt = turn_end.told;
        drop(turn_end);
        self.counters
            .note_capability("todo_turn_end_reminder_count", 1);
        let closing = match self.audience {
            Audience::Watched => "If you need the user, ask them.",
            Audience::Unwatched => {
                self.counters
                    .note_capability("todo_turn_end_reminder_headless_count", 1);
                "If something blocks them, say what in your reply."
            }
        };
        let mut text = format!(
            "[todo-reminder]\n\nYou stopped with {open} open todo item{}:\n",
            if open == 1 { "" } else { "s" }
        );
        for (phase, items) in list.phases() {
            let indent = match phase {
                Some(phase) if items.iter().any(|item| item.status.is_open()) => {
                    let _ = writeln!(text, "{phase}");
                    "  "
                }
                Some(_) | None => "",
            };
            for item in items.iter().filter(|item| item.status.is_open()) {
                let _ = writeln!(text, "{indent}- {} {}", item.id, item.text);
            }
        }
        let _ = write!(
            text,
            "\nContinue with them, or mark each `done` (or `dropped`, when it is no longer needed) with `merge: #t`. {closing} (Reminder {attempt}/{max})"
        );
        session_message_to_loop(&SessionAgentMessage::Custom(CustomMessage {
            custom_type: TODO_REMINDER_CUSTOM_TYPE.to_string(),
            content: UserContent::Text(text),
            display: false,
            details: Some(json!({ "reason": "turn_end", "attempt": attempt, "max": max })),
            timestamp: crate::autonomous::now_millis(),
            rest: serde_json::Map::default(),
        }))
    }

    /// Whether the turn's call policy lets it ask the user: an untrusted turn may not, so it is
    /// neither counted nor told.
    fn may_ask(&self) -> bool {
        self.policy.as_ref().is_none_or(|policy| {
            policy
                .admit(CallKind::HostRequest {
                    kind: "question.ask",
                    payload: &Value::Null,
                })
                .is_ok()
        })
    }

    fn stretch(&self) -> std::sync::MutexGuard<'_, Stretch> {
        self.stretch.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn turn_end(&self) -> std::sync::MutexGuard<'_, TurnEnd> {
        self.turn_end.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

impl SessionEngine {
    /// The hidden `[todo-reminder]` row a turn that ended naturally with open todo items
    /// continues on, for the embedding's natural-turn-end continuation hook; `None` leaves the
    /// turn's end alone (nothing open, the reply asks the user, `wake` is pending, a budget is
    /// spent, or the prompt had its `todoRemindersMax` reminders).
    pub async fn todo_turn_end_reminder(
        &self,
        message: &AssistantMessage,
        wake: TurnEndWake,
    ) -> Option<AgentMessage> {
        let reminder = &self.todo_reminder;
        let wake = if self.has_background_bash() || self.session.agent().has_queued_messages() {
            TurnEndWake::Pending
        } else {
            wake
        };
        let budget_spent = reminder.cost.spent_out()
            || self.goal_state().await.status == GoalStatus::BudgetLimited;
        reminder.turn_ended(&TurnEndFacts {
            message,
            wake,
            budget_spent,
        })
    }
}

/// Whether a reply's closing text asks the user something, so the turn waits for them rather
/// than being reminded to go on: its last line or last sentence is a question, it closes with a
/// request for a reply (`Please confirm ...`, `... let me know`), or a one-line recommendation
/// follows a question (`Which should I use?` then `I'd recommend Postgres.`).
pub(crate) fn asks_the_user(text: &str) -> bool {
    let paragraphs: Vec<&str> = text
        .trim()
        .split("\n\n")
        .map(str::trim)
        .filter(|paragraph| !paragraph.is_empty())
        .collect();
    let Some(closing) = paragraphs.last() else {
        return false;
    };
    let plain = |line: &str| {
        line.trim()
            .trim_start_matches(['-', '*', '>', '#', ' '])
            .trim_matches(['*', '_', '`', ' '])
            .to_lowercase()
    };
    let question = |line: &str| plain(line).ends_with(['?', '\u{ff1f}']);
    let last_line = closing.lines().last().unwrap_or_default();
    let last_sentence = closing
        .rsplit_terminator(['.', '!'])
        .next()
        .unwrap_or_default();
    let cue = |line: &str| {
        let line = plain(line);
        let line = line.strip_prefix("please ").unwrap_or(&line);
        [
            "confirm", "reply", "choose", "pick", "decide", "advise", "answer", "approve",
        ]
        .iter()
        .any(|word| {
            line.strip_prefix(word)
                .is_some_and(|rest| !rest.starts_with(char::is_alphanumeric))
        }) || [
            "let me know",
            "if you confirm",
            "your call",
            "awaiting your",
        ]
        .iter()
        .any(|phrase| line.contains(phrase))
    };
    if question(last_line) || question(last_sentence) || cue(last_line) {
        return true;
    }
    let recommends = |line: &str| {
        let line = plain(line);
        [
            "i recommend",
            "i'd recommend",
            "i would recommend",
            "my recommendation",
            "recommendation:",
            "recommended:",
        ]
        .iter()
        .any(|opening| line.starts_with(opening))
    };
    match paragraphs.len().checked_sub(2).map(|at| paragraphs[at]) {
        Some(previous) if closing.lines().count() == 1 => {
            let previous_last = previous.lines().last().unwrap_or_default();
            cue(previous_last) || (question(previous_last) && recommends(closing))
        }
        Some(_) | None => false,
    }
}

#[cfg(test)]
mod tests;
