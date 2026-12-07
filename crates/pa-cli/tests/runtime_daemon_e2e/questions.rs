//! A session's kernel questions, todo list and notifications on the runtime
//! daemon (phase 8d-2e), against the old daemon (the `pa-daemon` supervisor)
//! on the same faux turns:
//!
//! - a turn's `ask` while no client that can answer is attached settles as
//!   `no_user` at once;
//! - with a client attached that declared `user_questions` (pa-tui's attach,
//!   through `wire2_compat` on the runtime daemon), a turn's `todo`,
//!   `agent-send to: 'user` and `ask` reach it as the old `todo_update`,
//!   `kernel_notification`, `question_open` and `question_closed` session
//!   events, the question waits, a client attaching meanwhile reads it as
//!   `state.pendingQuestion`, and `answer_question` settles it with the old
//!   reply; answering it again is the old refusal.
//!
//! The old daemon's answers, recorded before it was deleted, are the
//! reference: a golden holds them ([`super::daemon_golden`]).

use pa_types::daemon::DaemonCommand;
use pa_types::wire2::ClientFrame;
use serde_json::{json, Value};

use super::daemon_golden::DaemonGolden;
use super::info::runtime_answers;
use super::switches::read_as_the_tui_does;
use super::turns::{cell, Attached};
use super::{Bed, Client};

/// The runtime daemon runs offline, as the old daemon did for its golden.
const OFFLINE: &[(&str, &str)] = &[("PI_OFFLINE", "1")];

/// The capabilities pa-tui's attach declares that matter here.
const TUI_CAPABILITIES: [&str; 3] = ["attach_snapshot", "event_sequence", "user_questions"];

/// The session events the interaction surface sends.
const INTERACTION_EVENTS: [&str; 4] = [
    "todo_update",
    "kernel_notification",
    "question_open",
    "question_closed",
];

/// Two turns: one that asks with nobody to answer, one that sets the todo
/// list, notifies and asks.
fn responses() -> Value {
    json!([
        cell(
            "Asking first.",
            "(cdr (assq 'status (ask \"Ready?\" (list \"yes\" \"no\") default: \"no\")))"
        ),
        "asked first",
        cell(
            "Asking second.",
            "(begin (todo (list \"ship\")) (agent-send \"ready\" to: 'user) \
             (cdr (assq 'answer (ask \"Proceed?\" (list \"yes\" \"no\")))))"
        ),
        "asked second",
    ])
}

/// What both daemons are compared on.
#[derive(Debug, PartialEq, serde::Serialize, serde::Deserialize)]
struct Seen {
    /// Whether the first turn's cell came back `no_user`.
    first_no_user: bool,
    /// The interaction events of the second turn, in order, without their
    /// `meta`.
    events: Vec<Value>,
    /// `state.pendingQuestion` of an attach while the question waits.
    pending: Value,
    /// The answer's response, and the response to answering it again.
    answered: Value,
    stale: Value,
}

/// `value` with the question's id `id` written as `<question>`.
fn masked(value: &Value, id: &str) -> Value {
    serde_json::from_str(&value.to_string().replace(id, "<question>")).unwrap()
}

/// Whether a tool result of the `get_messages` answer `messages` (its data)
/// reads `no_user`.
fn answered_no_user(messages: &Value) -> bool {
    messages["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|message| message["role"] == "toolResult")
        .any(|message| message["content"].to_string().contains("no_user"))
}

/// The interaction events among `events`, without their `meta`.
fn interaction_events(events: &[Value]) -> Vec<Value> {
    events
        .iter()
        .filter(|event| INTERACTION_EVENTS.contains(&event["type"].as_str().unwrap_or_default()))
        .map(|event| {
            let mut event = event.clone();
            event.as_object_mut().unwrap().remove("meta");
            event
        })
        .collect()
}

/// The open question's id among `events`.
fn question_id(events: &[Value]) -> String {
    events
        .iter()
        .find(|event| event["type"] == "question_open")
        .and_then(|event| event["question"]["id"].as_str())
        .expect("a question opened")
        .to_string()
}

/// The answer to the question `id`.
fn answer(id: &str) -> Value {
    json!({ "type": "answer_question", "questionId": id,
            "reply": { "status": "answered", "answer": ["yes"] } })
}

fn attach(client_id: &str, capabilities: &[&str]) -> Value {
    json!({ "type": "attach", "clientId": client_id, "capabilities": capabilities })
}

/// `command` on session `id` through the compat layer, as one call sent on
/// `session`'s connection; the response the TUI reads.
async fn compat_call(session: &mut Attached, mut command: Value) -> Value {
    command["activeSessionId"] = json!(session.id);
    let kind = command["type"].as_str().unwrap().to_string();
    let command: DaemonCommand = serde_json::from_value(command).unwrap();
    let request = session.request_id();
    let frames = pa_tui::wire2_request_frames(request, command).expect("a mapped command");
    let [frame @ ClientFrame::Call { .. }] = frames.as_slice() else {
        panic!("{kind} is one call, not {frames:?}");
    };
    // The frames the call publishes before its reply stay with the session.
    let outcome = session.request(frame).await;
    read_as_the_tui_does(&pa_tui::wire2_response_frame(&kind, outcome).unwrap())
}

/// The session events of `session`'s stream, as the TUI reads them.
fn stream_events(session: &Attached) -> Vec<Value> {
    let events = session.events("stream");
    pa_tui::wire2_live_frames(&events)
        .expect("mapped frames")
        .into_iter()
        .filter(|frame| frame["type"] == "session_event")
        .map(|frame| frame["event"].clone())
        .collect()
}

#[tokio::test(flavor = "multi_thread")]
async fn questions_wait_for_an_answering_client_as_their_golden() {
    let bed = Bed::new();
    let golden = DaemonGolden::open("questions", &bed);
    let old: Seen = golden.take("flow");

    let workspace = bed.dir.path().join("runtime-project");
    std::fs::create_dir_all(&workspace).unwrap();
    // The second turn ends with its todo item open: the turn-end reminder, which would continue
    // the run past the script, is not what this flow compares.
    std::fs::create_dir_all(bed.agent_dir()).unwrap();
    std::fs::write(
        bed.agent_dir().join("settings.json"),
        json!({ "todoReminders": false }).to_string(),
    )
    .unwrap();
    let _daemon = bed.runtime_daemon_with(&json!({ "responses": responses() }), OFFLINE);
    let mut session = Attached::open(&bed, &workspace).await;
    let accepted = session.publish("first", None).await;
    session.done(&accepted["task"]).await;
    let id = session.id.clone();
    let (mut reader, _) = Client::connect(&bed.runtime_socket()).await;
    let messages = runtime_answers(&mut reader, &id, vec![json!({ "type": "get_messages" })]).await;
    let first_no_user = answered_no_user(&messages[0]["data"]);

    let attached = compat_call(&mut session, attach("tui:1", &TUI_CAPABILITIES)).await;
    assert_eq!(attached["success"], true, "{attached}");
    let accepted = session.publish("second", None).await;
    session.until_streamed("question_open").await;
    let question = question_id(&stream_events(&session));
    let late = runtime_answers(
        &mut reader,
        &id,
        vec![attach("late:1", &["attach_snapshot"])],
    )
    .await;
    let pending = late[0]["data"]["snapshot"]["state"]["pendingQuestion"].clone();
    let answered = compat_call(&mut session, answer(&question)).await;
    session.done(&accepted["task"]).await;
    let stale = compat_call(&mut session, answer(&question)).await;
    let runtime = Seen {
        first_no_user,
        events: masked(
            &json!(interaction_events(&stream_events(&session))),
            &question,
        )
        .as_array()
        .unwrap()
        .clone(),
        pending: masked(&pending, &question),
        answered,
        stale: masked(&stale, &question),
    };
    let question_open = json!({ "type": "question_open", "question": {
        "id": "<question>", "text": "Proceed?", "kind": "single",
        "choices": ["yes", "no"], "allowOther": true } });
    let expected = Seen {
        first_no_user: true,
        events: vec![
            json!({ "type": "todo_update", "todos": { "items": [
                { "id": "1", "text": "ship", "status": "pending" } ] } }),
            json!({ "type": "kernel_notification",
                    "notification": { "message": "ready", "level": "info" } }),
            question_open.clone(),
            json!({ "type": "question_closed", "questionId": "<question>",
                    "status": "answered" }),
        ],
        pending: question_open["question"].clone(),
        answered: json!({ "type": "response", "command": "answer_question", "success": true }),
        stale: json!({ "type": "response", "command": "answer_question", "success": false,
                       "error": "question \"<question>\" is not open" }),
    };
    assert_eq!(old, expected);
    assert_eq!(runtime, expected);
    golden.check("flow", &runtime);
}

/// A turn that ends with an open todo item is reminded of it and the run goes on within the same
/// task: the scripted cell after the reminder closes the item, and the run's last reply is the
/// one after it.
#[tokio::test(flavor = "multi_thread")]
async fn a_turn_ending_with_an_open_todo_item_continues_the_run() {
    let bed = Bed::new();
    let workspace = bed.dir.path().join("reminded-project");
    std::fs::create_dir_all(&workspace).unwrap();
    let _daemon = bed.runtime_daemon_with(
        &json!({ "responses": [
            cell("Planning.", "(begin (todo (list \"ship\")) #t)"),
            "planned",
            cell(
                "Shipping.",
                "(begin (todo '(((task . \"ship\") (status . \"done\"))) merge: #t) #t)"
            ),
            "shipped",
        ] }),
        OFFLINE,
    );
    let mut session = Attached::open(&bed, &workspace).await;
    let accepted = session.publish("ship it", None).await;
    session.done(&accepted["task"]).await;
    let id = session.id.clone();
    let (mut reader, _) = Client::connect(&bed.runtime_socket()).await;
    let answers = runtime_answers(
        &mut reader,
        &id,
        vec![attach("late:1", &["attach_snapshot"])],
    )
    .await;
    let state = &answers[0]["data"]["snapshot"]["state"];
    let texts: Vec<String> = stream_events(&session)
        .iter()
        .filter(|event| event["type"] == "message_end" && event["message"]["role"] == "assistant")
        .filter_map(|event| {
            event["message"]["content"][0]["text"]
                .as_str()
                .map(str::to_string)
        })
        .collect();
    assert_eq!(
        (state["todos"].clone(), texts),
        (
            json!({ "items": [{ "id": "1", "text": "ship", "status": "done" }] }),
            vec![
                "Planning.".to_string(),
                "planned".to_string(),
                "Shipping.".to_string(),
                "shipped".to_string(),
            ],
        )
    );
}
