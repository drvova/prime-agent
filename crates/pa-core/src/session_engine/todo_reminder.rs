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
//! The cells are counted as they finish (the session's after-tool-call hook), against the hub's
//! list, never by re-reading the transcript; the row is steered onto the agent, so the loop
//! appends it after the cell's result, like a nested context file
//! (`super::nested_context`). It is `display: false`: the user's chat and the attach window never
//! show it, and the model reads it as a user turn (`super::messages::convert_to_llm`).
//!
//! Only where a user watches the list: a root session (a subagent's list has no user) whose
//! interaction hub has a surface (a headless run's has none, and its `ask` answers `no_user`),
//! in a turn its call policy lets ask the user (an untrusted turn may not, so it is not told).

use std::sync::{Arc, Mutex, OnceLock, PoisonError, Weak};

use pa_agent::agent::Agent;
use pa_agent::agent_loop::AfterToolCallFn;
use pa_agent::types::AgentEvent;
use pa_types::ai::UserContent;
use pa_types::session::CustomMessage;
use pa_types::todo::{TodoList, TodoStatus};
use serde_json::{json, Value};

use super::telemetry::SessionCounters;
use super::{session_message_to_loop, SessionAgentMessage};
use crate::interaction::InteractionHub;
use crate::kernel::call_policy::{CallKind, CallPolicy};

/// The row's custom type.
pub(crate) const TODO_REMINDER_CUSTOM_TYPE: &str = "todo_reminder";

/// Cells in one run without an open list at which the run is told to set one; also the cells
/// that make a run count as multi-step work (`multi_cell_turn_count`).
const NO_LIST_CELLS: u32 = 4;

/// Cells in a row without a change to a list with open items at which the run is told to update
/// it.
const STALE_CELLS: u32 = 6;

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
#[derive(Debug, Default)]
struct Stretch {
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

impl Stretch {
    /// A run starts over `list`.
    fn run_started(&mut self, list: TodoList) {
        *self = Self {
            list,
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
        let open = list
            .items
            .iter()
            .any(|item| item.status != TodoStatus::Done);
        let owed = if open {
            (self.stale_cells >= STALE_CELLS).then_some(Reminder::Stale)
        } else {
            (self.run_cells >= NO_LIST_CELLS && !self.changed_this_run).then_some(Reminder::NoList)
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

/// One session's todo reminder (see the module docs).
pub(crate) struct TodoReminder {
    hub: Arc<InteractionHub>,
    policy: Option<Arc<dyn CallPolicy>>,
    counters: Arc<SessionCounters>,
    /// The agent the rows steer onto; weak so the agent's own hook does not keep it alive.
    agent: OnceLock<Weak<Agent>>,
    stretch: Mutex<Stretch>,
}

impl TodoReminder {
    /// The reminder of a session at RLM `depth` whose list is `hub`'s and whose calls `policy`
    /// admits; `None` where no user watches the list (a subagent, a headless hub).
    pub(crate) fn for_session(
        depth: u32,
        hub: &Arc<InteractionHub>,
        policy: Option<Arc<dyn CallPolicy>>,
        counters: Arc<SessionCounters>,
    ) -> Option<Arc<Self>> {
        (depth == 0 && hub.has_surface()).then(|| {
            Arc::new(Self {
                hub: Arc::clone(hub),
                policy,
                counters,
                agent: OnceLock::new(),
                stretch: Mutex::default(),
            })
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
                    reminder.stretch().run_started(list);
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

    /// Count an `eval` cell that finished leaving `list`: the row to steer when it left the run
    /// owing a reminder. A turn that may not ask the user (an untrusted one) is neither counted
    /// nor told.
    pub(super) fn cell_finished(&self, list: &TodoList) -> Option<pa_agent::types::AgentMessage> {
        let may_ask = self.policy.as_ref().is_none_or(|policy| {
            policy
                .admit(CallKind::HostRequest {
                    kind: "question.ask",
                    payload: &Value::Null,
                })
                .is_ok()
        });
        if !may_ask {
            return None;
        }
        let outcome = self.stretch().cell(list);
        for (property, counted) in [
            ("multi_cell_turn_count", outcome.multi_cell_turn),
            (
                "todo_set_after_reminder_count",
                outcome.changed_after_reminder,
            ),
            ("todo_reminder_count", outcome.reminder.is_some()),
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

    fn stretch(&self) -> std::sync::MutexGuard<'_, Stretch> {
        self.stretch.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

#[cfg(test)]
mod tests;
