//! The `todo.get` / `todo.set` / `todo.update` host requests: validation, the persisted snapshot
//! row, and the change announcement.
//!
//! Payloads (camelCase, the kernel's `todo`):
//! - `todo.set {items: [{text, id?, status?, note?, phase?} | {phase, items: [...]}]}` replaces
//!   the list (an empty list clears it); a phase entry stands for its items (strings or items),
//!   each in that phase. A missing id becomes the next free number, a missing status `pending`.
//! - `todo.update {changes: [{id | task, status?, text?, note?}]}` patches the items each change
//!   names, by id or by exact text, all or none; `note: ""` clears a note.
//!
//! One task is active at a time: a set keeps the first `in_progress` item, and a change that
//! starts an item sets any other active one back to `pending`.
//!
//! Every request replies with the whole list (`{items: [...]}`).

use std::collections::HashSet;
use std::sync::Arc;

use anyhow::{anyhow, bail, Context};
use pa_types::session::FileEntry;
use pa_types::todo::{TodoItem, TodoList, TodoStatus, TODO_LIST_CUSTOM_TYPE};
use serde_json::Value;

use super::{lock, InteractionEvent, InteractionHub};
use crate::kernel::shared::{host_handler, HostRequestHandlers};
use crate::session::manager::SessionManager;

/// The most items one list holds: a plan, not a backlog.
const MAX_ITEMS: usize = 100;

/// The longest item text, note or phase name, in characters.
const MAX_TEXT_CHARS: usize = 500;

/// The most open tasks a missing item's error quotes.
const QUOTED_OPEN_TASKS: usize = 5;

/// The todo list a `session_todo_list` custom entry persisted, if `entry` is one.
pub(crate) fn persisted_todo_list(entry: &FileEntry) -> Option<TodoList> {
    let FileEntry::Custom { payload, .. } = entry else {
        return None;
    };
    if payload.custom_type != TODO_LIST_CUSTOM_TYPE {
        return None;
    }
    serde_json::from_value(payload.data.clone()?).ok()
}

pub(super) fn register(
    hub: &Arc<InteractionHub>,
    session: &Arc<tokio::sync::Mutex<SessionManager>>,
    handlers: &mut HostRequestHandlers,
) {
    for request_type in ["todo.get", "todo.set", "todo.update"] {
        let hub = Arc::clone(hub);
        let session = Arc::clone(session);
        handlers.register(
            request_type,
            host_handler(move |payload| {
                let hub = Arc::clone(&hub);
                let session = Arc::clone(&session);
                async move {
                    let list = match request_type {
                        "todo.set" => commit(&hub, &session, |_| parse_list(&payload.data)).await?,
                        "todo.update" => {
                            commit(&hub, &session, |current| patched(current, &payload.data))
                                .await?
                        }
                        _ => hub.todos(),
                    };
                    Ok(serde_json::to_value(list)?)
                }
            }),
        );
    }
}

/// Build the next list from the current one, persist it as the branch's newest snapshot, then
/// adopt and announce it. The session lock serializes concurrent mutations (a kernel can issue
/// several host requests at once), and the row lands first: a failed write leaves the previous
/// list in force and surfaces the error to the kernel.
async fn commit(
    hub: &InteractionHub,
    session: &tokio::sync::Mutex<SessionManager>,
    next: impl FnOnce(&TodoList) -> anyhow::Result<TodoList>,
) -> anyhow::Result<TodoList> {
    let mut session = session.lock().await;
    let list = next(&hub.todos())?;
    session
        .append_custom_entry(TODO_LIST_CUSTOM_TYPE, Some(serde_json::to_value(&list)?))
        .context("persisting the todo list")?;
    drop(session);
    let previous = std::mem::replace(&mut *lock(&hub.todos), list.clone());
    if let Some(counters) = hub.counters() {
        counters.note_todo_change(&previous, &list);
    }
    hub.publish(InteractionEvent::TodosChanged(list.clone()));
    Ok(list)
}

fn parse_list(data: &Value) -> anyhow::Result<TodoList> {
    let entries = data
        .get("items")
        .and_then(Value::as_array)
        .ok_or_else(|| anyhow!("todo.set requires an items list"))?;
    // A phase entry (`{phase, items}`) stands for its items, each in that phase.
    let mut items: Vec<(&Value, Option<String>)> = Vec::new();
    for entry in entries {
        match entry.get("items") {
            None | Some(Value::Null) => items.push((entry, None)),
            Some(Value::Array(phase_items)) => {
                let phase = entry
                    .get("phase")
                    .and_then(Value::as_str)
                    .ok_or_else(|| anyhow!("a todo phase needs a 'phase name beside its 'items"))?;
                let phase = checked_text(phase, "phase")?;
                for item in phase_items {
                    items.push((item, Some(phase.clone())));
                }
            }
            Some(_) => bail!("a todo phase's 'items is a list of items"),
        }
    }
    if items.len() > MAX_ITEMS {
        bail!("a todo list holds at most {MAX_ITEMS} items");
    }
    let mut seen = HashSet::new();
    for (item, _) in &items {
        if let Some(id) = item.get("id").and_then(Value::as_str) {
            if !seen.insert(id.to_string()) {
                bail!("duplicate todo id \"{id}\"");
            }
        }
    }
    let mut next_id = 1usize;
    let mut parsed = Vec::with_capacity(items.len());
    for (item, group_phase) in items {
        let id = match item.get("id") {
            None | Some(Value::Null) => loop {
                let candidate = next_id.to_string();
                next_id += 1;
                if seen.insert(candidate.clone()) {
                    break candidate;
                }
            },
            Some(Value::String(id)) if !id.trim().is_empty() => id.clone(),
            Some(_) => bail!("a todo id must be a non-empty string"),
        };
        let text = match item {
            Value::String(text) => text.as_str(),
            _ => item
                .get("text")
                .and_then(Value::as_str)
                .ok_or_else(|| anyhow!("todo \"{id}\" needs text"))?,
        };
        let phase = match (group_phase, item.get("phase")) {
            (Some(phase), _) => Some(phase),
            (None, None | Some(Value::Null)) => None,
            (None, Some(phase)) => Some(checked_text(
                phase
                    .as_str()
                    .ok_or_else(|| anyhow!("todo phase must be a string"))?,
                "phase",
            )?),
        };
        parsed.push(TodoItem {
            text: checked_text(text, "text")?,
            status: match item.get("status") {
                None | Some(Value::Null) => TodoStatus::Pending,
                Some(value) => parse_status(value)?,
            },
            note: match item.get("note") {
                None | Some(Value::Null) => None,
                Some(value) => parse_note(value)?,
            },
            phase,
            id,
        });
    }
    // One task is active at a time: the first `in_progress` item keeps it.
    let mut active = false;
    for item in &mut parsed {
        if item.status == TodoStatus::InProgress {
            if active {
                item.status = TodoStatus::Pending;
            }
            active = true;
        }
    }
    Ok(TodoList { items: parsed })
}

/// Apply every change of a `todo.update` batch to `current`, or none: the first change that does
/// not apply fails the batch and the list stays as it was.
fn patched(current: &TodoList, data: &Value) -> anyhow::Result<TodoList> {
    let changes = data
        .get("changes")
        .and_then(Value::as_array)
        .filter(|changes| !changes.is_empty())
        .ok_or_else(|| anyhow!("todo.update requires a non-empty changes list"))?;
    let mut list = current.clone();
    for change in changes {
        let at = match (
            change.get("id").and_then(Value::as_str),
            change.get("task").and_then(Value::as_str),
        ) {
            (Some(_), Some(_)) => {
                bail!("a todo change names its item by 'id or by 'task, not both")
            }
            (None, None) => bail!("a todo change names the item it changes by 'id or 'task"),
            (Some(id), None) => list
                .items
                .iter()
                .position(|item| item.id == id)
                .ok_or_else(|| missing(current, &format!("no todo with id \"{id}\"")))?,
            (None, Some(task)) => {
                let mut matching = list
                    .items
                    .iter()
                    .enumerate()
                    .filter(|(_, item)| item.text == task.trim());
                let at = matching
                    .next()
                    .map(|(at, _)| at)
                    .ok_or_else(|| missing(current, &format!("no todo \"{task}\"")))?;
                if matching.next().is_some() {
                    bail!("more than one todo reads \"{task}\"; name it by 'id");
                }
                at
            }
        };
        if let Some(value) = change.get("status").filter(|value| !value.is_null()) {
            let status = parse_status(value)?;
            // Starting a task sets any other active one back to pending.
            if status == TodoStatus::InProgress {
                for item in &mut list.items {
                    if item.status == TodoStatus::InProgress {
                        item.status = TodoStatus::Pending;
                    }
                }
            }
            list.items[at].status = status;
        }
        if let Some(text) = change.get("text").filter(|value| !value.is_null()) {
            let text = text
                .as_str()
                .ok_or_else(|| anyhow!("todo text must be a string"))?;
            list.items[at].text = checked_text(text, "text")?;
        }
        if let Some(value) = change.get("note").filter(|value| !value.is_null()) {
            list.items[at].note = parse_note(value)?;
        }
    }
    Ok(list)
}

/// The error for a change whose item is not on the list: `what`, then the open tasks of `list` as
/// it stood before the batch (the first [`QUOTED_OPEN_TASKS`], by id and text).
fn missing(list: &TodoList, what: &str) -> anyhow::Error {
    if list.items.is_empty() {
        return anyhow!("{what}; the list is empty (set one first)");
    }
    let open: Vec<&TodoItem> = list.open_items().collect();
    if open.is_empty() {
        return anyhow!("{what}; the list has no open tasks");
    }
    let quoted: Vec<String> = open
        .iter()
        .take(QUOTED_OPEN_TASKS)
        .map(|item| format!("{} \"{}\"", item.id, item.text))
        .collect();
    let more = open.len().saturating_sub(QUOTED_OPEN_TASKS);
    let rest = if more > 0 {
        format!(" (+{more} more)")
    } else {
        String::new()
    };
    anyhow!(
        "{what}; open tasks: {}{rest}; nothing was changed",
        quoted.join(", ")
    )
}

fn parse_status(value: &Value) -> anyhow::Result<TodoStatus> {
    value
        .as_str()
        .and_then(TodoStatus::from_slug)
        .ok_or_else(|| anyhow!("todo status must be one of pending, in_progress, done, dropped"))
}

/// A note: an empty string clears it.
fn parse_note(value: &Value) -> anyhow::Result<Option<String>> {
    let note = value
        .as_str()
        .ok_or_else(|| anyhow!("todo note must be a string"))?;
    if note.trim().is_empty() {
        return Ok(None);
    }
    checked_text(note, "note").map(Some)
}

fn checked_text(text: &str, field: &str) -> anyhow::Result<String> {
    let text = text.trim();
    if text.is_empty() {
        bail!("todo {field} must not be empty");
    }
    if text.chars().count() > MAX_TEXT_CHARS {
        bail!("todo {field} is longer than {MAX_TEXT_CHARS} characters");
    }
    Ok(text.to_string())
}
