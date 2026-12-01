//! Context edits: the model's own edits of what it re-reads. With the kernel's `context-edit` the
//! model drops `eval` results that turned out to be dead ends, restores them, and leaves a short
//! note on a result (a correction of what it concluded there). Adapted from Nodecode's working
//! context (`src/engine/working-context.lisp`, MIT), which also edits only the model's copy.
//!
//! The edits change the request view only, beside context thinning and the spend line: the stored
//! transcript, what clients show and what the loop guard compares keep every result as the tool
//! returned it. Each edit is saved in the transcript as a custom entry
//! ([`CONTEXT_EDIT_CUSTOM_TYPE`], never part of the model's context), and a session folds its
//! branch's entries as it is built, so a reopened or revived session renders the same view. The
//! view is a function of the stored history: a result no edit names renders the same bytes on
//! every request, so the prompt cache holds up to the earliest result an edit changes, which is
//! the one cache miss the model pays for an edit.
//!
//! Addressing: each `eval` result ends in the view with `[result <handle>]`, its handle the first
//! eight hex digits of the SHA-256 of its tool call id. A tool call id is the one identity a result
//! keeps through compaction, thinning and a restart (an ordinal shifts when compaction removes
//! older results), but provider ids run to thirty characters; eight hex digits keep the marker a
//! few tokens and tell a session's results apart. A full tool call id (as `history-read
//! #:tool-call` and the thinning pointer name it) is accepted too, and a handle two results share
//! is refused as ambiguous.
//!
//! The edits are loaded from the branch the session is built on: a tree move inside a running
//! session keeps them, and an edit of a result the new branch does not hold changes nothing.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, Mutex, PoisonError, Weak};

use anyhow::{anyhow, bail};
use pa_agent::agent_loop::TransformContextFn;
use pa_agent::types::{AgentMessage, Message, ToolResultContent};
use pa_types::session::FileEntry;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

use super::turn_boundary::TurnBoundaryRequests;
use crate::kernel::shared::{host_handler, HostRequestHandlers};
use crate::settings::types::ContextEditsSettings;

/// The custom entry type each edit is saved as.
pub(crate) const CONTEXT_EDIT_CUSTOM_TYPE: &str = "context_edit";

/// The longest note a result may carry.
const NOTE_MAX_CHARS: usize = 500;

/// How much of a dropped result's first line its stub keeps.
const PREVIEW_CHARS: usize = 80;

/// One saved edit: results dropped, results restored, and notes set (an empty note clears one),
/// each by tool call id.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
struct Edit {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    drop: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    restore: Vec<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    notes: BTreeMap<String, String>,
}

/// The edits in force: the dropped results and the notes, by tool call id.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
struct Edits {
    dropped: BTreeSet<String>,
    notes: BTreeMap<String, String>,
}

impl Edits {
    fn apply(&mut self, edit: &Edit) {
        self.dropped.extend(edit.drop.iter().cloned());
        for id in &edit.restore {
            self.dropped.remove(id);
        }
        for (id, note) in &edit.notes {
            if note.is_empty() {
                self.notes.remove(id);
            } else {
                self.notes.insert(id.clone(), note.clone());
            }
        }
    }
}

/// What one `context-edit` call did, for adoption telemetry (counts only).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ContextEditFact {
    /// Results dropped.
    Dropped(u64),
    /// Results restored.
    Restored(u64),
    /// Notes set or cleared.
    Noted(u64),
    /// A call refused: the setting is off, or a handle or note was invalid.
    Refused,
}

/// Observes each `context-edit` call's facts.
pub(crate) type ContextEditObserver = Arc<dyn Fn(ContextEditFact) + Send + Sync>;

/// One session's context edits: whether they are on, and the edits in force.
#[derive(Clone)]
pub(crate) struct ContextEdits {
    enabled: bool,
    edits: Arc<Mutex<Edits>>,
}

impl ContextEdits {
    /// The `contextEdits` settings (on when unset) with the edits `branch` saved.
    pub(crate) fn load<'a>(
        raw: Option<&ContextEditsSettings>,
        branch: impl IntoIterator<Item = &'a FileEntry>,
    ) -> Self {
        let mut edits = Edits::default();
        for entry in branch {
            if let FileEntry::Custom { payload, .. } = entry {
                if payload.custom_type == CONTEXT_EDIT_CUSTOM_TYPE {
                    if let Some(edit) = payload
                        .data
                        .clone()
                        .and_then(|data| serde_json::from_value::<Edit>(data).ok())
                    {
                        edits.apply(&edit);
                    }
                }
            }
        }
        Self {
            enabled: raw.and_then(|raw| raw.enabled).unwrap_or(true),
            edits: Arc::new(Mutex::new(edits)),
        }
    }

    /// The request-view transform that runs `inner` and then applies the edits; `inner` alone
    /// when they are off.
    pub(crate) fn view(&self, inner: TransformContextFn) -> TransformContextFn {
        if !self.enabled {
            return inner;
        }
        let edits = Arc::clone(&self.edits);
        Arc::new(move |messages, signal| {
            let viewed = inner(messages, signal);
            let edits = Arc::clone(&edits);
            Box::pin(async move {
                let messages = viewed.await?;
                let edits = edits.lock().unwrap_or_else(PoisonError::into_inner).clone();
                Ok(with_edits(messages, &edits))
            })
        })
    }

    /// Register `context_edit.apply` and `context_edit.status`, which reach the session's agent
    /// and transcript through `requests`.
    pub(crate) fn register(
        &self,
        handlers: &mut HostRequestHandlers,
        requests: &Arc<TurnBoundaryRequests>,
        observer: Option<ContextEditObserver>,
    ) {
        // Weak: the kernel holds its handlers for its whole life.
        let requests: Weak<TurnBoundaryRequests> = Arc::downgrade(requests);
        let apply = {
            let (edits, requests) = (self.clone(), requests.clone());
            host_handler(move |payload| {
                let (edits, requests, observer) =
                    (edits.clone(), requests.clone(), observer.clone());
                async move {
                    let outcome = edits.apply(&requests, &payload.data).await;
                    if let Some(observer) = &observer {
                        match &outcome {
                            Ok((edit, _)) => {
                                for fact in [
                                    ContextEditFact::Dropped(edit.drop.len() as u64),
                                    ContextEditFact::Restored(edit.restore.len() as u64),
                                    ContextEditFact::Noted(edit.notes.len() as u64),
                                ] {
                                    observer(fact);
                                }
                            }
                            Err(_) => observer(ContextEditFact::Refused),
                        }
                    }
                    outcome.map(|(_, status)| status)
                }
            })
        };
        handlers.register("context_edit.apply", apply);
        let status = {
            let (edits, requests) = (self.clone(), requests);
            host_handler(move |_payload| {
                let (edits, requests) = (edits.clone(), requests.clone());
                async move {
                    let messages = match requests.upgrade().and_then(|requests| requests.bound()) {
                        Some(runtime) => runtime.agent.state().await.messages,
                        None => Vec::new(),
                    };
                    Ok(edits.status(&messages))
                }
            })
        };
        handlers.register("context_edit.status", status);
    }

    /// Resolve and save one call's edit, then hold it in force: the saved edit and the status
    /// after it.
    async fn apply(
        &self,
        requests: &Weak<TurnBoundaryRequests>,
        data: &Value,
    ) -> anyhow::Result<(Edit, Value)> {
        if !self.enabled {
            bail!(
                "context-edit is off: the user set \"contextEdits\": {{\"enabled\": false}} in the settings"
            );
        }
        let Some(runtime) = requests.upgrade().and_then(|requests| requests.bound()) else {
            bail!("the session is still starting; try again");
        };
        let messages = runtime.agent.state().await.messages.clone();
        let results = kernel_results(&messages);
        let resolve = |field: &str| -> anyhow::Result<Vec<String>> {
            data.get(field)
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .map(|value| {
                    let wanted = value
                        .as_str()
                        .ok_or_else(|| anyhow!("context-edit: #:{field} takes result handles"))?;
                    resolve_handle(&results, wanted)
                })
                .collect()
        };
        let mut edit = Edit {
            drop: resolve("drop")?,
            restore: resolve("restore")?,
            notes: BTreeMap::new(),
        };
        if let Some(note) = data.get("note").and_then(Value::as_str) {
            if note.chars().count() > NOTE_MAX_CHARS {
                bail!("context-edit: a note holds at most {NOTE_MAX_CHARS} characters");
            }
            let targets = match data.get("at").and_then(Value::as_str) {
                Some(at) => vec![resolve_handle(&results, at)?],
                None if !edit.drop.is_empty() => edit.drop.clone(),
                None => bail!("context-edit: #:note needs #:at, or results to #:drop"),
            };
            edit.notes = targets
                .into_iter()
                .map(|id| (id, note.trim().to_string()))
                .collect();
        }
        if edit == Edit::default() {
            bail!("context-edit: name results to #:drop or #:restore, or a #:note");
        }
        runtime
            .session
            .lock()
            .await
            .append_custom_entry(CONTEXT_EDIT_CUSTOM_TYPE, Some(serde_json::to_value(&edit)?))?;
        self.edits
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .apply(&edit);
        Ok((edit, self.status(&messages)))
    }

    /// `{enabled, dropped, notes}`: the dropped results' handles and each note by handle, for
    /// the results `messages` hold.
    fn status(&self, messages: &[AgentMessage]) -> Value {
        let edits = self
            .edits
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        let results = kernel_results(messages);
        let dropped: Vec<String> = results
            .iter()
            .filter(|id| edits.dropped.contains(**id))
            .map(|id| handle(id))
            .collect();
        let notes: BTreeMap<String, &String> = results
            .iter()
            .filter_map(|id| edits.notes.get(*id).map(|note| (handle(id), note)))
            .collect();
        json!({ "enabled": self.enabled, "dropped": dropped, "notes": notes })
    }
}

/// A result's handle: the first eight hex digits of its tool call id's SHA-256.
pub(crate) fn handle(tool_call_id: &str) -> String {
    let digest = Sha256::digest(tool_call_id.as_bytes());
    format!(
        "{:02x}{:02x}{:02x}{:02x}",
        digest[0], digest[1], digest[2], digest[3]
    )
}

/// The tool call ids of the `eval` results `messages` hold, in order.
fn kernel_results(messages: &[AgentMessage]) -> Vec<&str> {
    messages
        .iter()
        .filter_map(|message| match message {
            AgentMessage::Standard(Message::ToolResult(result))
                if pa_types::ai::is_kernel_tool_name(&result.tool_name) =>
            {
                Some(result.tool_call_id.as_str())
            }
            AgentMessage::Standard(_) | AgentMessage::Custom(_) => None,
        })
        .collect()
}

/// The tool call id `wanted` (a handle or a full tool call id) names among `results`.
fn resolve_handle(results: &[&str], wanted: &str) -> anyhow::Result<String> {
    let wanted = wanted.trim();
    if results.contains(&wanted) {
        return Ok(wanted.to_string());
    }
    let matching: Vec<&str> = results
        .iter()
        .copied()
        .filter(|id| handle(id) == wanted)
        .collect();
    match matching.as_slice() {
        [id] => Ok((*id).to_string()),
        [] => bail!("context-edit: no result in the context has the handle {wanted}"),
        [_, _, ..] => bail!(
            "context-edit: two results share the handle {wanted}; name one by its tool call id"
        ),
    }
}

/// `messages` with the edits applied to each `eval` result: a dropped one stands as a one-line
/// stub, a kept one ends with its note, and each kept one ends with its handle.
fn with_edits(mut messages: Vec<AgentMessage>, edits: &Edits) -> Vec<AgentMessage> {
    for message in &mut messages {
        let AgentMessage::Standard(Message::ToolResult(result)) = message else {
            continue;
        };
        if !pa_types::ai::is_kernel_tool_name(&result.tool_name) {
            continue;
        }
        let handle = handle(&result.tool_call_id);
        let note = edits.notes.get(&result.tool_call_id);
        if edits.dropped.contains(&result.tool_call_id) {
            let first_line: String = result
                .content
                .iter()
                .find_map(|block| match block {
                    ToolResultContent::Text(block) => {
                        block.text.lines().find(|line| !line.trim().is_empty())
                    }
                    ToolResultContent::Image(_) => None,
                })
                .unwrap_or("")
                .chars()
                .take(PREVIEW_CHARS)
                .collect();
            let reason = note.map_or(String::new(), |note| format!("; note: {note}"));
            result.content = vec![ToolResultContent::text(format!(
                "[dropped {handle}: {first_line}{reason}] (context-edit #:restore (list \"{handle}\")) brings it back"
            ))];
            continue;
        }
        if let Some(note) = note {
            result
                .content
                .push(ToolResultContent::text(format!("[note] {note}")));
        }
        result
            .content
            .push(ToolResultContent::text(format!("[result {handle}]")));
    }
    messages
}

#[cfg(test)]
mod tests;
