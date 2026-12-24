use std::sync::Arc;

use pa_types::todo::{TodoItem, TodoList, TodoStatus};

use pa_agent::types::{AssistantContent, TextContent, Usage};
use serde_json::json;

use super::*;
use crate::interaction::{InteractionEvent, InteractionSurface};
use crate::kernel::CallRefused;
use crate::session::manager::SessionManager;
use crate::session_engine::cost_limits::CostMeterSeed;
use crate::settings::SettingsManager;

/// The settings the unit tests run on: three turn-end reminders, no eager list.
const SETTINGS: TodoSettings = TodoSettings {
    turn_end_max: 3,
    eager: TodoEagerSetting::Default,
};

fn settings_with(value: &Value) -> SettingsManager {
    SettingsManager::in_memory(&serde_json::from_value(value.clone()).unwrap())
}

/// A session's spending gate under `settings`.
fn gate(settings: &SettingsManager) -> CostGate {
    let dir = tempfile::tempdir().unwrap();
    CostMeterSeed::of(
        &SessionManager::in_memory(dir.path()),
        settings,
        std::path::Path::new("/nonexistent"),
    )
    .gate(
        InteractionHub::headless(),
        Arc::new(SessionCounters::default()),
    )
}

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
                phase: (at > 0).then(|| "Fix".to_string()),
            })
            .collect(),
    }
}

/// The reminders a run told, by the cell (1-based) that left each, for the lists its cells left.
fn told(cells: &[TodoList]) -> Vec<(usize, Reminder)> {
    told_under(TodoEagerSetting::Default, cells)
}

fn told_under(eager: TodoEagerSetting, cells: &[TodoList]) -> Vec<(usize, Reminder)> {
    let mut stretch = Stretch::default();
    stretch.run_started(TodoList::default(), eager);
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

/// Under `todoEager: always` a run without a list is told after its first cell.
#[test]
fn an_eager_run_without_a_list_is_told_after_its_first_cell() {
    assert_eq!(
        told_under(TodoEagerSetting::Always, &vec![TodoList::default(); 3]),
        vec![(1, Reminder::NoList)]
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

/// Only a root session whose list a user watches is told cell by cell, but every session's turn
/// that ends with open items is reminded of them: a subagent's and a headless run's close
/// without pointing at a user. An untrusted turn is told neither.
#[test]
fn cells_are_told_where_watched_and_every_trusted_turn_end_is_reminded() {
    let watched = InteractionHub::with_surface(Arc::new(Watched));
    let headless = InteractionHub::headless();
    let open = list(&[TodoStatus::Pending]);
    let told = |depth, hub: &Arc<InteractionHub>, policy| {
        let reminder = TodoReminder::for_session(
            depth,
            hub,
            policy,
            Arc::new(SessionCounters::default()),
            SETTINGS,
            gate(&settings_with(&json!({}))),
        );
        let cells = (0..6)
            .filter_map(|_| reminder.cell_finished(&TodoList::default()))
            .count();
        hub.set_todos_for_test(open.clone());
        let closing = ended(&reminder, "Fixed it.", TurnEndWake::Idle).map(|text| {
            text.lines()
                .last()
                .unwrap_or_default()
                .rsplit_once(" with `merge: #t`. ")
                .map_or_default(|(_, closing)| closing.to_string())
        });
        hub.set_todos_for_test(TodoList::default());
        (cells, closing)
    };
    let to_user = Some("If you need the user, ask them. (Reminder 1/3)".to_string());
    let to_reply =
        Some("If something blocks them, say what in your reply. (Reminder 1/3)".to_string());
    assert_eq!(
        [
            told(0, &watched, None),
            told(1, &watched, None),
            told(0, &headless, None),
            told(1, &headless, None),
            told(
                0,
                &watched,
                Some(Arc::new(Untrusted) as Arc<dyn CallPolicy>)
            ),
        ],
        [
            (1, to_user),
            (0, to_reply.clone()),
            (0, to_reply.clone()),
            (0, to_reply),
            (0, None),
        ]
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

/// A reply that ended its turn with `text`, as the loop's natural turn end sees it.
fn reply(text: &str, stop_reason: StopReason) -> AssistantMessage {
    AssistantMessage {
        content: vec![AssistantContent::Text(TextContent {
            text: text.to_string(),
            text_signature: None,
        })],
        api: String::new(),
        provider: String::new(),
        model: String::new(),
        response_model: None,
        response_id: None,
        diagnostics: None,
        usage: Usage::zero(),
        stop_reason,
        stop_reason_raw: None,
        error_message: None,
        timestamp: 0,
    }
}

/// A watched root session's reminder over a hub holding `list`, on `settings` and `cost`.
fn watched_reminder(list: &TodoList, settings: TodoSettings, cost: CostGate) -> Arc<TodoReminder> {
    let hub = InteractionHub::with_surface(Arc::new(Watched));
    hub.set_todos_for_test(list.clone());
    TodoReminder::for_session(
        0,
        &hub,
        None,
        Arc::new(SessionCounters::default()),
        settings,
        cost,
    )
}

/// The text of a reminder row, if `row` is one.
fn reminder_text(row: Option<AgentMessage>) -> Option<String> {
    let AgentMessage::Custom(custom) = row? else {
        return None;
    };
    let content = &custom.payload["content"];
    content
        .as_str()
        .or_else(|| content[0]["text"].as_str())
        .map(str::to_string)
}

fn ended(reminder: &TodoReminder, text: &str, wake: TurnEndWake) -> Option<String> {
    reminder_text(reminder.turn_ended(&TurnEndFacts {
        message: &reply(text, StopReason::Stop),
        wake,
        budget_spent: false,
    }))
}

/// A turn that ends with open items gets a row listing them by phase, the run's continuation;
/// once a cell ran after it the next turn end is reminded again, up to the prompt's maximum.
#[test]
fn a_turn_ending_with_open_items_is_reminded_up_to_the_maximum() {
    let list = list(&[
        TodoStatus::Done,
        TodoStatus::InProgress,
        TodoStatus::Pending,
    ]);
    let reminder = watched_reminder(&list, SETTINGS, gate(&settings_with(&json!({}))));
    let mut told = Vec::new();
    for _ in 0..4 {
        told.push(ended(&reminder, "Fixed the parser.", TurnEndWake::Idle));
        reminder.cell_finished(&list);
    }
    assert_eq!(
        told[0].as_deref(),
        Some(
            "[todo-reminder]\n\nYou stopped with 2 open todo items:\nFix\n  - 2 step 2\n  - 3 step 3\n\nContinue with them, or mark each `done` (or `dropped`, when it is no longer needed) with `merge: #t`. If you need the user, ask them. (Reminder 1/3)"
        )
    );
    assert_eq!(
        told.iter().map(Option::is_some).collect::<Vec<_>>(),
        vec![true, true, true, false]
    );
}

/// A turn end is left alone while the last reminder waits for a cell, when the reply asks the
/// user something, when something will wake the session, after an interrupted turn, and when a
/// budget is spent.
#[test]
fn a_turn_end_is_left_alone_when_the_run_should_stop() {
    let list = list(&[TodoStatus::InProgress]);
    let reminder = || watched_reminder(&list, SETTINGS, gate(&settings_with(&json!({}))));
    let waiting = reminder();
    assert!(ended(&waiting, "Done.", TurnEndWake::Idle).is_some());
    let facts = |message, wake, budget_spent| {
        reminder()
            .turn_ended(&TurnEndFacts {
                message,
                wake,
                budget_spent,
            })
            .is_some()
    };
    let natural = reply("Fixed it.", StopReason::Stop);
    assert_eq!(
        [
            ended(&waiting, "Done.", TurnEndWake::Idle).is_some(),
            ended(
                &reminder(),
                "Should I also update the docs?",
                TurnEndWake::Idle
            )
            .is_some(),
            ended(&reminder(), "Fixed it.", TurnEndWake::Pending).is_some(),
            facts(&reply("", StopReason::Aborted), TurnEndWake::Idle, false),
            facts(&natural, TurnEndWake::Idle, true),
            facts(&natural, TurnEndWake::Idle, false),
        ],
        [false, false, false, false, false, true]
    );
}

/// The reply's closing text decides whether it waits for the user: a closing question, a
/// request for a reply, or a recommendation after a question; a report does not.
#[test]
fn a_reply_that_asks_the_user_is_told_apart_from_a_report() {
    let cases = [
        ("Fixed the parser and ran the suite.", false),
        ("Which store should I use?", true),
        ("I fixed it. Want me to push it as well?", true),
        ("Please confirm the migration before I run it.", true),
        (
            "The two options are above. Let me know which you prefer.",
            true,
        ),
        ("Which should I use?\n\nI'd recommend Postgres.", true),
        ("What changed: the lexer.\n\nAll tests pass.", false),
        ("- **Next:** pick a name?", true),
        ("Picked up the fix from main.", false),
    ];
    assert_eq!(cases.map(|(text, _)| (text, asks_the_user(text))), cases);
}

/// `todoReminders: false` switches the turn-end reminder off, and `todoRemindersMax` sets the
/// prompt's maximum.
#[test]
fn the_settings_switch_the_turn_end_reminder_off_or_cap_it() {
    assert_eq!(
        [
            settings_with(&json!({})).get_todo_reminders_max(),
            settings_with(&json!({ "todoReminders": false, "todoRemindersMax": 5 }))
                .get_todo_reminders_max(),
            settings_with(&json!({ "todoRemindersMax": 1 })).get_todo_reminders_max(),
        ],
        [3, 0, 1]
    );
    let off = watched_reminder(
        &list(&[TodoStatus::Pending]),
        TodoSettings {
            turn_end_max: 0,
            ..SETTINGS
        },
        gate(&settings_with(&json!({}))),
    );
    assert_eq!(ended(&off, "Done.", TurnEndWake::Idle), None);
}
