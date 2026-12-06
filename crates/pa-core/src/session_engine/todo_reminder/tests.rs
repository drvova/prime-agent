use std::sync::Arc;

use pa_types::todo::{TodoItem, TodoList, TodoStatus};

use super::*;
use crate::interaction::{InteractionEvent, InteractionSurface};
use crate::kernel::CallRefused;

fn list(statuses: &[TodoStatus]) -> TodoList {
    TodoList {
        items: statuses
            .iter()
            .enumerate()
            .map(|(at, status)| TodoItem {
                id: (at + 1).to_string(),
                text: format!("step {}", at + 1),
                status: *status,
                note: None,
            })
            .collect(),
    }
}

/// The reminders a run told, by the cell (1-based) that left each, for the lists its cells left.
fn told(cells: &[TodoList]) -> Vec<(usize, Reminder)> {
    let mut stretch = Stretch::default();
    stretch.run_started(TodoList::default());
    cells
        .iter()
        .enumerate()
        .filter_map(|(at, list)| {
            stretch
                .cell(list)
                .reminder
                .map(|reminder| (at + 1, reminder))
        })
        .collect()
}

/// A run with no list is told at its fourth cell, and only once however long it goes on.
#[test]
fn a_run_without_a_list_is_told_once_at_its_fourth_cell() {
    assert_eq!(
        told(&vec![TodoList::default(); 10]),
        vec![(4, Reminder::NoList)]
    );
}

/// An open list unchanged for six cells is told once per stale stretch: a change starts the
/// next stretch, which is told again six unchanged cells later.
#[test]
fn an_open_list_unchanged_for_six_cells_is_told_once_per_stale_stretch() {
    let set = list(&[TodoStatus::InProgress, TodoStatus::Pending]);
    let advanced = list(&[TodoStatus::Done, TodoStatus::InProgress]);
    let mut cells = vec![set; 10];
    cells.extend(vec![advanced; 8]);
    assert_eq!(
        told(&cells),
        vec![(7, Reminder::Stale), (17, Reminder::Stale)]
    );
}

/// An attached user, for a hub whose list someone watches.
struct Watched;

impl InteractionSurface for Watched {
    fn user_available(&self) -> bool {
        true
    }

    fn publish(&self, _event: InteractionEvent) {}

    fn persisted_todos(&self) -> Option<TodoList> {
        None
    }
}

/// An untrusted turn's policy: nothing that reaches past the session, `ask` included.
struct Untrusted;

impl CallPolicy for Untrusted {
    fn admit(&self, call: CallKind<'_>) -> Result<(), CallRefused> {
        Err(CallRefused {
            call: match call {
                CallKind::HostRequest { kind, .. } => kind.to_string(),
                CallKind::Native { name, .. } => name.to_string(),
            },
            refused_for: crate::kernel::RefusedFor::UntrustedTurn,
        })
    }
}

/// Only a root session whose list a user watches, in a turn that may ask the user, is told: a
/// subagent and a headless run get no reminder, and an untrusted turn's cells are not told.
#[test]
fn only_a_watched_root_sessions_trusted_turn_is_told() {
    let counters = || Arc::new(SessionCounters::default());
    let watched = InteractionHub::with_surface(Arc::new(Watched));
    let reminded = |reminder: Option<Arc<TodoReminder>>| {
        reminder.map(|reminder| {
            (0..6)
                .filter_map(|_| reminder.cell_finished(&TodoList::default()))
                .count()
        })
    };
    assert_eq!(
        [
            reminded(TodoReminder::for_session(0, &watched, None, counters())),
            reminded(TodoReminder::for_session(1, &watched, None, counters())),
            reminded(TodoReminder::for_session(
                0,
                &InteractionHub::headless(),
                None,
                counters()
            )),
            reminded(TodoReminder::for_session(
                0,
                &watched,
                Some(Arc::new(Untrusted)),
                counters()
            )),
        ],
        [Some(1), None, None, Some(0)]
    );
}

/// Over a real session and kernel: a run's fourth cell without a list leaves the hidden
/// reminder right after its result in the next request, once; the list the run then sets and
/// updates with the prompt's own merge form is the hub's.
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread")]
async fn the_reminder_follows_the_fourth_cell_hidden_and_once() {
    use pa_agent::scripted::ScriptedProvider;
    use serde_json::json;

    use crate::session_engine::engine::{create_session, SessionEngine, SessionEngineConfig};
    use crate::session_engine::PromptOptions;

    let model = pa_agent::types::Model {
        id: "m".into(),
        name: "m".into(),
        api: "test".into(),
        provider: "test".into(),
        base_url: "http://localhost".into(),
        reasoning: false,
        cost: pa_agent::types::UsageCost::default(),
        context_window: 200_000,
        max_tokens: 1_000,
        max_tokens_explicit: false,
    };
    let dir = tempfile::tempdir().unwrap();
    let cwd = dir.path().join("project");
    std::fs::create_dir_all(&cwd).unwrap();
    let hub = InteractionHub::with_surface(Arc::new(Watched));
    let provider = Arc::new(ScriptedProvider::new(model.clone()));
    let engine: SessionEngine = create_session(SessionEngineConfig {
        cwd,
        agent_dir: dir.path().join("agent"),
        model: Some(model),
        stream_fn: Some(provider.stream_fn()),
        interaction: Some(Arc::clone(&hub)),
        daemonless: true,
        ..Default::default()
    })
    .await
    .unwrap();
    for code in [
        "(+ 1 1)",
        "(+ 1 2)",
        "(+ 1 3)",
        "(+ 1 4)",
        "(todo (list \"inspect\" \"fix\"))",
        "(todo '(((id . \"2\") (status . \"done\"))) merge: #t)",
    ] {
        provider.push_tool_call_turn(None, vec![("cell", "eval", json!({ "code": code }))]);
    }
    provider.push_text_turn("done");
    engine.prompt("go", PromptOptions::default()).await.unwrap();
    engine.session.agent().wait_for_idle().await;
    let stored: Vec<serde_json::Value> = engine
        .session
        .agent()
        .state()
        .await
        .messages
        .iter()
        .filter_map(|message| match message {
            pa_agent::types::AgentMessage::Custom(custom) => Some(custom.payload.clone()),
            pa_agent::types::AgentMessage::Standard(_) => None,
        })
        .filter(|row| row["customType"] == TODO_REMINDER_CUSTOM_TYPE)
        .map(|row| json!({ "display": row["display"], "details": row["details"] }))
        .collect();
    engine.dispose_kernel().await;
    let requests = provider.calls();
    let tail = |request: &pa_agent::stream::LlmContext| -> Vec<serde_json::Value> {
        request.messages[request.messages.len() - 2..]
            .iter()
            .map(|message| {
                let message = serde_json::to_value(message).unwrap();
                json!({ "role": message["role"], "text": message["content"][0]["text"] })
            })
            .collect()
    };
    let reminders = requests
        .iter()
        .map(|request| {
            request
                .messages
                .iter()
                .filter(|message| {
                    serde_json::to_value(message).unwrap()["content"][0]["text"]
                        .as_str()
                        .is_some_and(|text| text.starts_with("[todo-reminder]"))
                })
                .count()
        })
        .collect::<Vec<_>>();
    let statuses: Vec<TodoStatus> = hub.todos().items.iter().map(|item| item.status).collect();
    assert_eq!(
        (tail(&requests[4])[1].clone(), reminders, stored, statuses),
        (
            json!({ "role": "user", "text": Reminder::NoList.text() }),
            vec![0, 0, 0, 0, 1, 1, 1],
            vec![json!({ "display": false, "details": { "reason": "no_list" } })],
            vec![TodoStatus::Pending, TodoStatus::Done],
        )
    );
    assert_eq!(tail(&requests[4])[0]["role"], "toolResult");
}
