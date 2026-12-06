//! The session todo list's wire state, carried to every attached surface by the `todo_update`
//! session event and the attach snapshot's `state.todos` field, and persisted as the
//! `session_todo_list` custom entry (the newest entry on the branch wins). The list's host-request
//! handling lives in pa-core; the kernel reaches it through `todo.*`.

use serde::{Deserialize, Serialize};

/// The custom-entry type a todo list snapshot persists under.
pub const TODO_LIST_CUSTOM_TYPE: &str = "session_todo_list";

/// The session event type a todo list change rides.
pub const TODO_UPDATE_EVENT: &str = "todo_update";

/// One item's lifecycle status.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TodoStatus {
    Pending,
    InProgress,
    Done,
    /// Given up without being done: closed, never counted as done.
    Dropped,
}

impl TodoStatus {
    /// The wire slug (`"pending"`, `"in_progress"`, `"done"`, `"dropped"`).
    #[must_use]
    pub fn slug(self) -> &'static str {
        match self {
            TodoStatus::Pending => "pending",
            TodoStatus::InProgress => "in_progress",
            TodoStatus::Done => "done",
            TodoStatus::Dropped => "dropped",
        }
    }

    /// Parse a wire slug.
    #[must_use]
    pub fn from_slug(slug: &str) -> Option<Self> {
        match slug {
            "pending" => Some(TodoStatus::Pending),
            "in_progress" => Some(TodoStatus::InProgress),
            "done" => Some(TodoStatus::Done),
            "dropped" => Some(TodoStatus::Dropped),
            _ => None,
        }
    }

    /// Whether work remains on the item (`pending` or `in_progress`).
    #[must_use]
    pub fn is_open(self) -> bool {
        match self {
            TodoStatus::Pending | TodoStatus::InProgress => true,
            TodoStatus::Done | TodoStatus::Dropped => false,
        }
    }
}

/// One todo item: a stable id the kernel addresses it by, its text, status, an optional note, and
/// the phase it belongs to (none in a flat list).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TodoItem {
    pub id: String,
    pub text: String,
    pub status: TodoStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub phase: Option<String>,
}

/// The session todo list (empty when the session has none).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct TodoList {
    pub items: Vec<TodoItem>,
}

impl TodoList {
    /// The number of `done` items.
    #[must_use]
    pub fn done_count(&self) -> usize {
        self.items
            .iter()
            .filter(|item| item.status == TodoStatus::Done)
            .count()
    }

    /// The number of closed items: `done` and `dropped`.
    #[must_use]
    pub fn closed_count(&self) -> usize {
        self.items
            .iter()
            .filter(|item| !item.status.is_open())
            .count()
    }

    /// The items work remains on, in list order.
    pub fn open_items(&self) -> impl Iterator<Item = &TodoItem> {
        self.items.iter().filter(|item| item.status.is_open())
    }

    /// The `closed/total` progress readout (`3/7`): a dropped item counts as closed.
    #[must_use]
    pub fn progress(&self) -> String {
        format!("{}/{}", self.closed_count(), self.items.len())
    }

    /// The list's phases in order, each with its items; a flat list is one group named `None`.
    /// Items of one phase need not be adjacent: each joins its phase's first group.
    #[must_use]
    pub fn phases(&self) -> Vec<(Option<&str>, Vec<&TodoItem>)> {
        let mut phases: Vec<(Option<&str>, Vec<&TodoItem>)> = Vec::new();
        for item in &self.items {
            let phase = item.phase.as_deref();
            match phases.iter_mut().find(|(name, _)| *name == phase) {
                Some((_, items)) => items.push(item),
                None => phases.push((phase, vec![item])),
            }
        }
        phases
    }

    /// The item being worked on: the first `in_progress` item.
    #[must_use]
    pub fn active(&self) -> Option<&TodoItem> {
        self.items
            .iter()
            .find(|item| item.status == TodoStatus::InProgress)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_wire_shape_round_trips_with_snake_case_statuses() {
        let list = TodoList {
            items: vec![
                TodoItem {
                    id: "1".to_string(),
                    text: "read".to_string(),
                    status: TodoStatus::Done,
                    note: None,
                    phase: None,
                },
                TodoItem {
                    id: "2".to_string(),
                    text: "write".to_string(),
                    status: TodoStatus::InProgress,
                    note: Some("half".to_string()),
                    phase: Some("Build".to_string()),
                },
                TodoItem {
                    id: "3".to_string(),
                    text: "polish".to_string(),
                    status: TodoStatus::Dropped,
                    note: None,
                    phase: Some("Build".to_string()),
                },
            ],
        };
        let wire = serde_json::to_value(&list).unwrap();
        assert_eq!(
            wire,
            serde_json::json!({"items": [
                {"id": "1", "text": "read", "status": "done"},
                {"id": "2", "text": "write", "status": "in_progress", "note": "half", "phase": "Build"},
                {"id": "3", "text": "polish", "status": "dropped", "phase": "Build"},
            ]})
        );
        assert_eq!(serde_json::from_value::<TodoList>(wire).unwrap(), list);
        assert_eq!(list.progress(), "2/3");
        assert_eq!(list.active().map(|item| item.id.as_str()), Some("2"));
    }
}
