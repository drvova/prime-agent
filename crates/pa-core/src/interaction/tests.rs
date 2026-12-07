use std::sync::{Arc, Mutex};
use std::time::Duration;

use pa_types::question::{
    Choice, ChoiceNote, FormValues, NoteImage, Question, QuestionItem, QuestionKind, QuestionReply,
    QuestionStatus,
};
use pa_types::todo::{TodoItem, TodoList, TodoStatus};
use serde_json::{json, Value};

use super::{InteractionEvent, InteractionHub, InteractionSurface};
use crate::kernel::shared::{HostRequestHandlers, HostRequestPayload};
use crate::session::manager::SessionManager;

/// A scripted surface: records every event, and its availability is a switch the test flips.
#[derive(Default)]
struct ScriptedSurface {
    available: Mutex<bool>,
    events: Mutex<Vec<InteractionEvent>>,
    opened: tokio::sync::Notify,
}

impl InteractionSurface for ScriptedSurface {
    fn user_available(&self) -> bool {
        *self.available.lock().unwrap()
    }

    fn persisted_todos(&self) -> Option<TodoList> {
        None
    }

    fn publish(&self, event: InteractionEvent) {
        let opened = matches!(event, InteractionEvent::QuestionOpened(_));
        self.events.lock().unwrap().push(event);
        if opened {
            self.opened.notify_one();
        }
    }
}

impl ScriptedSurface {
    fn attached() -> Arc<Self> {
        let surface = Arc::new(Self::default());
        *surface.available.lock().unwrap() = true;
        surface
    }
}

/// Bounded wait for an observable condition: a hang fails the test instead of the suite.
async fn within<T>(future: impl std::future::Future<Output = T>) -> T {
    tokio::time::timeout(Duration::from_secs(10), future)
        .await
        .expect("timed out waiting")
}

fn handlers_for(
    hub: &Arc<InteractionHub>,
    session: SessionManager,
) -> (HostRequestHandlers, Arc<tokio::sync::Mutex<SessionManager>>) {
    let session = Arc::new(tokio::sync::Mutex::new(session));
    let mut handlers = HostRequestHandlers::default();
    hub.register_host_handlers(&session, &mut handlers);
    (handlers, session)
}

async fn call(handlers: &HostRequestHandlers, request_type: &str, data: Value) -> Value {
    let handler = handlers.get(request_type).unwrap().clone();
    handler(HostRequestPayload { data }).await.unwrap()
}

fn item(id: &str, text: &str, status: TodoStatus, note: Option<&str>) -> TodoItem {
    TodoItem {
        id: id.to_string(),
        text: text.to_string(),
        status,
        note: note.map(str::to_string),
        phase: None,
    }
}

fn question(kind: QuestionKind, choices: &[&str], default: &[&str]) -> Value {
    json!({
        "id": "q1",
        "items": [{
            "text": "Which store?",
            "kind": match kind {
                QuestionKind::Text => "text",
                QuestionKind::Single => "single",
                QuestionKind::Multi => "multi",
                QuestionKind::YesNo => "yes_no",
                QuestionKind::Deck => "deck",
            },
            "choices": choices,
            "default": default,
        }],
    })
}

/// A form of three: a choice with a label, a description and a recommendation, a yes/no
/// recommending yes, and a deck of two cards, under a context.
fn form() -> Value {
    json!({
        "id": "q1",
        "context": "The cache needs a store.",
        "items": [
            {"key": "db", "text": "Which database?", "kind": "single", "default": ["pg"],
             "choices": [{"value": "pg", "label": "Postgres", "description": "already in compose"}, "sqlite"]},
            {"key": "tests", "text": "Run the slow suite?", "kind": "yes_no", "default": ["yes"]},
            {"key": "files", "text": "Keep these files?", "kind": "deck", "cards": ["a.rs", "b.rs"]},
        ],
    })
}

fn values(answer: &[&str]) -> FormValues {
    FormValues {
        answer: answer.iter().map(ToString::to_string).collect(),
        ..FormValues::default()
    }
}

/// `todo.set` assigns ids and statuses, `todo.update` patches one item, `todo.get` reads the
/// list back, and the surface sees every change; a reopened session file adopts the newest list.
#[tokio::test]
async fn todo_round_trips_and_survives_a_session_reload() {
    let dir = tempfile::TempDir::new().unwrap();
    let mut session = SessionManager::in_memory(dir.path());
    let session_file = session.materialize_session_file(Some(dir.path().to_path_buf()));
    // The kernel runs inside a turn, so an assistant row precedes every todo row (and makes the
    // session file durable).
    session
        .append_message(pa_types::session::AgentMessage::Assistant(
            pa_types::ai::AssistantMessage {
                content: vec![],
                api: "openai-completions".to_string(),
                provider: "openai".to_string(),
                model: "m".to_string(),
                response_model: None,
                response_id: None,
                diagnostics: None,
                usage: pa_types::ai::Usage::default(),
                stop_reason: pa_types::ai::StopReason::ToolUse,
                stop_reason_raw: None,
                error_message: None,
                timestamp: 0,
                rest: serde_json::Map::default(),
            },
        ))
        .unwrap();
    let surface = ScriptedSurface::attached();
    let hub = InteractionHub::with_surface(surface.clone());
    let (handlers, _session) = handlers_for(&hub, session);

    call(
        &handlers,
        "todo.set",
        json!({"items": [
            {"text": "read the code"},
            {"text": "write the fix", "status": "in_progress"},
            {"id": "ship", "text": "ship it", "note": "after review"},
        ]}),
    )
    .await;
    call(
        &handlers,
        "todo.update",
        json!({"changes": [{"id": "1", "status": "done", "note": "skimmed"}]}),
    )
    .await;
    let expected = TodoList {
        items: vec![
            item("1", "read the code", TodoStatus::Done, Some("skimmed")),
            item("2", "write the fix", TodoStatus::InProgress, None),
            item("ship", "ship it", TodoStatus::Pending, Some("after review")),
        ],
    };
    assert_eq!(
        call(&handlers, "todo.get", json!({})).await,
        serde_json::to_value(&expected).unwrap()
    );
    let published: Vec<InteractionEvent> = surface.events.lock().unwrap().clone();
    assert_eq!(
        published.last(),
        Some(&InteractionEvent::TodosChanged(expected.clone()))
    );

    // A fresh hub over the reopened file (a worker restart, a resume) adopts the same list.
    let reopened = SessionManager::open(dir.path(), dir.path(), &session_file);
    let fresh = InteractionHub::headless();
    fresh.adopt_session(&reopened);
    assert_eq!(fresh.todos(), expected);
}

/// A todo handler's error for `data`, after `todo.set` set `items`.
async fn todo_error(items: Value, request_type: &str, data: Value) -> String {
    let dir = tempfile::TempDir::new().unwrap();
    let hub = InteractionHub::headless();
    let (handlers, _session) = handlers_for(&hub, SessionManager::in_memory(dir.path()));
    call(&handlers, "todo.set", json!({ "items": items })).await;
    let before = hub.todos();
    let handler = handlers.get(request_type).unwrap().clone();
    let error = handler(HostRequestPayload { data }).await.unwrap_err();
    assert_eq!(hub.todos(), before, "a refused change changes nothing");
    error.to_string()
}

/// A batch with a change that does not apply changes nothing (its earlier changes included),
/// and the error quotes the open tasks the change could have meant.
#[tokio::test]
async fn a_todo_batch_with_a_bad_change_changes_nothing_and_names_the_open_tasks() {
    assert_eq!(
        todo_error(
            json!([{"text": "a", "status": "done"}, {"text": "b"}, {"text": "c"}]),
            "todo.update",
            json!({"changes": [{"id": "2", "status": "done"}, {"task": "d", "status": "done"}]}),
        )
        .await,
        "no todo \"d\"; open tasks: 2 \"b\", 3 \"c\"; nothing was changed"
    );
}

/// A phase entry stands for its items, each in that phase; a change names its item by id or by
/// exact text; starting an item sets the active one back to pending; and a set keeps the first
/// of several active items.
#[tokio::test]
async fn todo_phases_text_addressing_and_one_active_item() {
    let dir = tempfile::TempDir::new().unwrap();
    let hub = InteractionHub::headless();
    let (handlers, _session) = handlers_for(&hub, SessionManager::in_memory(dir.path()));
    call(
        &handlers,
        "todo.set",
        json!({"items": [
            {"phase": "Investigate", "items": ["read the parser", {"text": "bisect", "status": "in_progress"}]},
            {"phase": "Fix", "items": [{"text": "fix it", "status": "in_progress"}]},
            "report",
        ]}),
    )
    .await;
    let phased = |id: &str, text: &str, status, phase: Option<&str>| TodoItem {
        phase: phase.map(str::to_string),
        ..item(id, text, status, None)
    };
    assert_eq!(
        hub.todos().items,
        vec![
            phased(
                "1",
                "read the parser",
                TodoStatus::Pending,
                Some("Investigate")
            ),
            phased("2", "bisect", TodoStatus::InProgress, Some("Investigate")),
            phased("3", "fix it", TodoStatus::Pending, Some("Fix")),
            phased("4", "report", TodoStatus::Pending, None),
        ]
    );
    call(
        &handlers,
        "todo.update",
        json!({"changes": [
            {"task": "bisect", "status": "dropped"},
            {"task": "fix it", "status": "in_progress"},
            {"id": "1", "status": "done"},
            {"task": "report", "status": "in_progress"},
        ]}),
    )
    .await;
    assert_eq!(
        hub.todos()
            .items
            .iter()
            .map(|item| item.status)
            .collect::<Vec<_>>(),
        vec![
            TodoStatus::Done,
            TodoStatus::Dropped,
            TodoStatus::Pending,
            TodoStatus::InProgress,
        ]
    );
}

/// No user can answer (print, RPC, a subagent nobody watches): the question settles at once as
/// `no_user` with the default, and nothing opens.
#[tokio::test]
async fn ask_without_a_user_settles_at_once_with_the_default() {
    let dir = tempfile::TempDir::new().unwrap();
    for hub in [
        InteractionHub::headless(),
        InteractionHub::with_surface(Arc::new(ScriptedSurface::default())),
    ] {
        let (handlers, _session) = handlers_for(&hub, SessionManager::in_memory(dir.path()));
        let reply = within(call(
            &handlers,
            "question.ask",
            question(QuestionKind::Single, &["sqlite", "redis"], &["sqlite"]),
        ))
        .await;
        assert_eq!(reply, json!({"status": "no_user", "answer": ["sqlite"]}));
        assert_eq!(hub.open_question(), None);
    }
}

/// With a user attached the question opens, waits, and returns the user's reply; the surface
/// sees the open and the close.
#[tokio::test]
async fn ask_returns_the_users_answer() {
    let dir = tempfile::TempDir::new().unwrap();
    let surface = ScriptedSurface::attached();
    let hub = InteractionHub::with_surface(surface.clone());
    let (handlers, _session) = handlers_for(&hub, SessionManager::in_memory(dir.path()));
    let asking = tokio::spawn({
        let handlers = handlers.clone();
        async move {
            call(
                &handlers,
                "question.ask",
                question(QuestionKind::Multi, &["a", "b", "c"], &[]),
            )
            .await
        }
    });
    within(surface.opened.notified()).await;
    let open = Question {
        id: "q1".to_string(),
        first: QuestionItem {
            key: None,
            text: "Which store?".to_string(),
            kind: QuestionKind::Multi,
            choices: vec![Choice::plain("a"), Choice::plain("b"), Choice::plain("c")],
            default: Vec::new(),
            allow_other: true,
            cards: Vec::new(),
        },
        more: Vec::new(),
        context: None,
        timeout_seconds: None,
        expires_at_ms: None,
    };
    assert_eq!(hub.open_question(), Some(open.clone()));
    // Beside the choices the user may type one answer of their own; two, or a blank one, are
    // refused and the question stays open.
    for refused in [vec!["y", "z"], vec!["a", " "]] {
        assert!(hub
            .answer(
                "q1",
                QuestionReply::Answered {
                    values: values(&refused),
                }
            )
            .is_err());
    }
    hub.answer(
        "q1",
        QuestionReply::Answered {
            values: values(&["a", "c", "my own"]),
        },
    )
    .unwrap();
    assert_eq!(
        within(asking).await.unwrap(),
        json!({"status": "answered", "answer": ["a", "c", "my own"]})
    );
    assert_eq!(
        surface.events.lock().unwrap().clone(),
        vec![
            InteractionEvent::QuestionOpened(open),
            InteractionEvent::QuestionClosed {
                question_id: "q1".to_string(),
                status: QuestionStatus::Answered,
            },
        ]
    );
}

/// The deadline submits the default as `timed_out`; a user who detaches mid-question leaves
/// `no_user`; an interrupted cell's `question.cancel` settles `cancelled`.
#[tokio::test(start_paused = true)]
async fn ask_settles_on_timeout_detach_and_cancel() {
    let dir = tempfile::TempDir::new().unwrap();
    let surface = ScriptedSurface::attached();
    let hub = InteractionHub::with_surface(surface.clone());
    let (handlers, _session) = handlers_for(&hub, SessionManager::in_memory(dir.path()));

    let mut timed = question(QuestionKind::Text, &[], &["keep going"]);
    timed["timeoutSeconds"] = json!(30);
    let before = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis();
    assert_eq!(
        call(&handlers, "question.ask", timed).await,
        json!({"status": "timed_out", "answer": ["keep going"]})
    );
    // The open question carried its deadline, so every surface counts down to one moment.
    let expires = match surface.events.lock().unwrap().first() {
        Some(InteractionEvent::QuestionOpened(question)) => question.expires_at_ms,
        other => panic!("the question opened first: {other:?}"),
    };
    let expires = u128::from(expires.expect("a timed question carries its deadline"));
    assert!(
        (before + 30_000..before + 31_000).contains(&expires),
        "{expires} vs {before}"
    );

    let detach = tokio::spawn({
        let handlers = handlers.clone();
        async move {
            call(
                &handlers,
                "question.ask",
                question(QuestionKind::Single, &["x", "y"], &["y"]),
            )
            .await
        }
    });
    surface.opened.notified().await;
    *surface.available.lock().unwrap() = false;
    hub.presence_changed();
    assert_eq!(
        detach.await.unwrap(),
        json!({"status": "no_user", "answer": ["y"]})
    );

    *surface.available.lock().unwrap() = true;
    let cancelled = tokio::spawn({
        let handlers = handlers.clone();
        async move {
            call(
                &handlers,
                "question.ask",
                question(QuestionKind::Text, &[], &[]),
            )
            .await
        }
    });
    surface.opened.notified().await;
    call(&handlers, "question.cancel", json!({"id": "q1"})).await;
    assert_eq!(
        cancelled.await.unwrap(),
        json!({"status": "cancelled", "answer": []})
    );
    assert_eq!(hub.open_question(), None);
}

/// A form of several questions opens as one: the first question's fields at the top, the rest
/// in `more`, the context above them; options keep their labels and descriptions. The reply
/// carries every answer and the user's notes on options.
#[tokio::test]
async fn a_form_asks_several_questions_and_returns_every_answer_and_note() {
    let dir = tempfile::TempDir::new().unwrap();
    let surface = ScriptedSurface::attached();
    let hub = InteractionHub::with_surface(surface.clone());
    let (handlers, _session) = handlers_for(&hub, SessionManager::in_memory(dir.path()));
    let asking = tokio::spawn({
        let handlers = handlers.clone();
        async move { call(&handlers, "question.ask", form()).await }
    });
    within(surface.opened.notified()).await;
    let open = hub.open_question().unwrap();
    assert_eq!(
        (
            open.context.as_deref(),
            open.first.choices[0].clone(),
            open.more
                .iter()
                .map(|item| (item.key.clone().unwrap(), item.kind))
                .collect::<Vec<_>>(),
        ),
        (
            Some("The cache needs a store."),
            Choice {
                value: "pg".to_string(),
                label: Some("Postgres".to_string()),
                description: Some("already in compose".to_string()),
            },
            vec![
                ("tests".to_string(), QuestionKind::YesNo),
                ("files".to_string(), QuestionKind::Deck),
            ],
        )
    );
    hub.answer(
        "q1",
        QuestionReply::Answered {
            values: FormValues {
                answer: vec!["sqlite".to_string()],
                more: vec![
                    vec!["no".to_string()],
                    vec!["yes".to_string(), "skip".to_string()],
                ],
                notes: vec![ChoiceNote {
                    item: 0,
                    choice: "pg".to_string(),
                    note: "only if we keep compose".to_string(),
                    images: Vec::new(),
                    image_handles: Vec::new(),
                }],
            },
        },
    )
    .unwrap();
    assert_eq!(
        within(asking).await.unwrap(),
        json!({
            "status": "answered",
            "answer": ["sqlite"],
            "more": [["no"], ["yes", "skip"]],
            "notes": [{"item": 0, "choice": "pg", "note": "only if we keep compose"}],
        })
    );
}

/// A note's images never reach the kernel's Scheme: the reply names them by handle, numbered
/// across the form's notes, and `question.note_images` hands them over once. An image past the
/// composer's limit is refused in the composer's words, and the question stays open.
#[tokio::test]
async fn a_notes_images_are_named_by_handle_and_an_oversized_one_is_refused() {
    let dir = tempfile::TempDir::new().unwrap();
    let surface = ScriptedSurface::attached();
    let hub = InteractionHub::with_surface(surface.clone());
    let (handlers, _session) = handlers_for(&hub, SessionManager::in_memory(dir.path()));
    let asking = tokio::spawn({
        let handlers = handlers.clone();
        async move { call(&handlers, "question.ask", form()).await }
    });
    within(surface.opened.notified()).await;
    let image = |data: String| NoteImage {
        mime_type: "image/png".to_string(),
        data,
    };
    let note = |choice: &str, images: Vec<NoteImage>| ChoiceNote {
        item: 0,
        choice: choice.to_string(),
        note: String::new(),
        images,
        image_handles: Vec::new(),
    };
    let reply = |notes| QuestionReply::Answered {
        values: FormValues {
            answer: vec!["sqlite".to_string()],
            more: vec![
                vec!["no".to_string()],
                vec!["yes".to_string(), "skip".to_string()],
            ],
            notes,
        },
    };
    // 21 MB of zeros, base64.
    let oversized = "A".repeat(21 * 1024 * 1024 / 3 * 4);
    let refused = hub
        .answer("q1", reply(vec![note("pg", vec![image(oversized)])]))
        .unwrap_err()
        .to_string();
    hub.answer(
        "q1",
        reply(vec![
            note("pg", vec![image("cGc=".to_string())]),
            note(
                "sqlite",
                vec![image("c3E=".to_string()), image("bGl0ZQ==".to_string())],
            ),
        ]),
    )
    .unwrap();
    let answered = within(asking).await.unwrap();
    let taken = call(
        &handlers,
        "question.note_images",
        json!({ "handles": ["image #3", "image #1"] }),
    )
    .await;
    let handler = handlers.get("question.note_images").unwrap().clone();
    let again = handler(HostRequestPayload {
        data: json!({ "handles": ["image #1"] }),
    })
    .await
    .unwrap_err()
    .to_string();
    assert_eq!(
        (refused, answered["notes"].clone(), taken, again),
        (
            "Image too large: 21.0 MB (limit 20.0 MB).".to_string(),
            json!([
                {"item": 0, "choice": "pg", "note": "", "images": ["image #1"]},
                {"item": 0, "choice": "sqlite", "note": "", "images": ["image #2", "image #3"]},
            ]),
            json!({ "images": [
                {"handle": "image #3", "mimeType": "image/png", "data": "bGl0ZQ=="},
                {"handle": "image #1", "mimeType": "image/png", "data": "cGc="},
            ] }),
            "no note image is kept as \"image #1\"".to_string(),
        )
    );
}

/// A form whose deadline passes submits the user's current values (the last draft), else every
/// question's recommendation; each draft starts the countdown over.
#[tokio::test(start_paused = true)]
async fn a_timeout_submits_the_draft_else_the_recommendations() {
    let dir = tempfile::TempDir::new().unwrap();
    let surface = ScriptedSurface::attached();
    let hub = InteractionHub::with_surface(surface.clone());
    let (handlers, _session) = handlers_for(&hub, SessionManager::in_memory(dir.path()));
    let mut timed = form();
    timed["timeoutSeconds"] = json!(30);
    assert_eq!(
        call(&handlers, "question.ask", timed.clone()).await,
        json!({"status": "timed_out", "answer": ["pg"], "more": [["yes"], []]})
    );

    let asking = tokio::spawn({
        let handlers = handlers.clone();
        async move { call(&handlers, "question.ask", timed).await }
    });
    within(surface.opened.notified()).await;
    tokio::time::sleep(Duration::from_secs(20)).await;
    hub.answer(
        "q1",
        QuestionReply::Draft {
            values: FormValues {
                answer: vec!["sqlite".to_string()],
                more: vec![vec!["no".to_string()], Vec::new()],
                notes: Vec::new(),
            },
        },
    )
    .unwrap();
    // Twenty seconds after the draft the first deadline is past, the reset one is not.
    tokio::time::sleep(Duration::from_secs(20)).await;
    assert_eq!(
        hub.open_question().map(|open| open.id),
        Some("q1".to_string())
    );
    // Paused time runs on to the reset deadline (a bounded wait would race it).
    assert_eq!(
        asking.await.unwrap(),
        json!({"status": "timed_out", "answer": ["sqlite"], "more": [["no"], []]})
    );
}

/// A timed form's draft names a note's images by the handles the surface attached them under:
/// the hub checks each as it is attached (refusing an oversized one in the composer's words),
/// lets a released one go, and a timeout submits the draft with the images its handles name.
#[tokio::test(start_paused = true)]
async fn a_timed_out_form_keeps_the_images_its_draft_names_by_handle() {
    let dir = tempfile::TempDir::new().unwrap();
    let surface = ScriptedSurface::attached();
    let hub = InteractionHub::with_surface(surface.clone());
    let (handlers, _session) = handlers_for(&hub, SessionManager::in_memory(dir.path()));
    let mut timed = form();
    timed["timeoutSeconds"] = json!(30);
    let asking = tokio::spawn({
        let handlers = handlers.clone();
        async move { call(&handlers, "question.ask", timed).await }
    });
    within(surface.opened.notified()).await;
    let attach = |handle: &str, data: String| QuestionReply::AttachNoteImage {
        handle: handle.to_string(),
        image: NoteImage {
            mime_type: "image/png".to_string(),
            data,
        },
    };
    hub.answer("q1", attach("n1", "cGc=".to_string())).unwrap();
    hub.answer("q1", attach("n2", "c3E=".to_string())).unwrap();
    // 21 MB of zeros, base64.
    let refused = hub
        .answer("q1", attach("n3", "A".repeat(21 * 1024 * 1024 / 3 * 4)))
        .unwrap_err()
        .to_string();
    hub.answer(
        "q1",
        QuestionReply::ReleaseNoteImage {
            handle: "n2".to_string(),
        },
    )
    .unwrap();
    hub.answer(
        "q1",
        QuestionReply::Draft {
            values: FormValues {
                answer: vec!["sqlite".to_string()],
                more: vec![vec!["no".to_string()], Vec::new()],
                notes: vec![ChoiceNote {
                    item: 0,
                    choice: "pg".to_string(),
                    note: "see the sketch".to_string(),
                    images: Vec::new(),
                    image_handles: vec!["n1".to_string(), "n2".to_string()],
                }],
            },
        },
    )
    .unwrap();
    // Paused time runs on to the deadline.
    let answered = asking.await.unwrap();
    let taken = call(
        &handlers,
        "question.note_images",
        json!({ "handles": ["image #1"] }),
    )
    .await;
    assert_eq!(
        (refused, answered, taken),
        (
            "Image too large: 21.0 MB (limit 20.0 MB).".to_string(),
            json!({"status": "timed_out", "answer": ["sqlite"], "more": [["no"], []],
                   "notes": [{"item": 0, "choice": "pg", "note": "see the sketch",
                              "images": ["image #1"]}]}),
            json!({ "images": [
                {"handle": "image #1", "mimeType": "image/png", "data": "cGc="},
            ] }),
        )
    );
}

/// The user starting a message of their own settles the form as `interrupted` with the answers
/// given so far; a question not reached yet has none.
#[tokio::test]
async fn an_interrupted_form_returns_the_answers_given_so_far() {
    let dir = tempfile::TempDir::new().unwrap();
    let surface = ScriptedSurface::attached();
    let hub = InteractionHub::with_surface(surface.clone());
    let (handlers, _session) = handlers_for(&hub, SessionManager::in_memory(dir.path()));
    let asking = tokio::spawn({
        let handlers = handlers.clone();
        async move { call(&handlers, "question.ask", form()).await }
    });
    within(surface.opened.notified()).await;
    hub.answer(
        "q1",
        QuestionReply::Interrupted {
            values: FormValues {
                answer: vec!["pg".to_string()],
                more: vec![Vec::new(), Vec::new()],
                notes: Vec::new(),
            },
        },
    )
    .unwrap();
    assert_eq!(
        within(asking).await.unwrap(),
        json!({"status": "interrupted", "answer": ["pg"], "more": [[], []]})
    );
    assert_eq!(
        surface.events.lock().unwrap().last(),
        Some(&InteractionEvent::QuestionClosed {
            question_id: "q1".to_string(),
            status: QuestionStatus::Interrupted,
        })
    );
}

/// `notify.send` publishes the ping and answers at once whether a user was attached; a headless
/// hub answers `delivered: false` and a bad level fails before anything is published.
#[tokio::test]
async fn notify_publishes_without_waiting_and_reports_delivery() {
    use pa_types::notification::{KernelNotification, NotificationLevel};
    let dir = tempfile::TempDir::new().unwrap();
    let surface = ScriptedSurface::attached();
    let hub = InteractionHub::with_surface(surface.clone());
    let (handlers, _session) = handlers_for(&hub, SessionManager::in_memory(dir.path()));
    assert_eq!(
        call(
            &handlers,
            "notify.send",
            json!({"message": "  tests pass  ", "level": "success"})
        )
        .await,
        json!({"delivered": true})
    );
    assert_eq!(
        *surface.events.lock().unwrap(),
        vec![InteractionEvent::Notified(KernelNotification {
            message: "tests pass".to_string(),
            level: NotificationLevel::Success,
        })]
    );
    let handler = handlers.get("notify.send").unwrap().clone();
    let error = handler(HostRequestPayload {
        data: json!({"message": "x", "level": "loud"}),
    })
    .await
    .unwrap_err();
    assert!(
        error.to_string().contains("level must be one of"),
        "{error}"
    );
    assert_eq!(surface.events.lock().unwrap().len(), 1);

    let headless = InteractionHub::headless();
    let (handlers, _session) = handlers_for(&headless, SessionManager::in_memory(dir.path()));
    assert_eq!(
        call(&handlers, "notify.send", json!({"message": "done"})).await,
        json!({"delivered": false})
    );
}
