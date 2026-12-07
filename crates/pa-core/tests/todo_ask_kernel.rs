#![cfg_attr(
    unix,
    expect(
        clippy::large_futures,
        reason = "a session's futures are large by design, as in src/lib.rs"
    )
)]

//! Verifier: the kernel `todo.*` and `ask(...)` APIs over a REAL kernel and the full
//! session-engine tool path. Session one sets and updates a todo list and asks a question a
//! scripted surface answers; session two reopens the session file in a fresh kernel (no
//! surface: headless), reads the same list back, and its `ask` settles as `no_user` at once.
//! No model call: the `ScriptedProvider` answers from the pushed turns.
#![cfg(unix)]

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use pa_agent::scripted::{tool_call_turn_steps, ScriptedProvider, ScriptedTurn};
use pa_core::interaction::{InteractionEvent, InteractionHub, InteractionSurface};
use pa_core::session::manager::SessionManager;
use pa_core::session_engine::engine::{create_session, SessionEngine, SessionEngineConfig};
use pa_core::session_engine::PromptOptions;
use pa_types::question::{ChoiceNote, FormValues, NoteImage, Question, QuestionReply};
use serde_json::json;

/// A form of three questions, read back by key, with the notes' values.
const FORM: &str = "(define form
           (list (question 'db \"Which database?\"
                           choices: (list (choice \"pg\" \"Postgres\" description: \"in compose\")
                                          (choice \"sqlite\" \"SQLite\"))
                           recommended: \"pg\")
                 (question 'tests \"Run the slow suite?\" kind: 'yes-no recommended: #t)
                 (question 'files \"Keep these files?\" kind: 'deck cards: (list \"a.rs\" \"b.rs\"))))
         (define reply (ask form context: \"The cache needs a store.\"))
         (displayln (cdr (assq 'status reply)))
         (displayln (cdr (assq 'answers reply)))
         (displayln (map (lambda (note) (map cdr note)) (cdr (assq 'notes reply))))";

/// A one-pixel PNG, as a note's image.
const ONE_PIXEL_PNG: &str =
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";

fn scripted_model() -> pa_agent::types::Model {
    serde_json::from_value(json!({
        "id": "faux-1", "name": "Faux", "api": "test", "provider": "faux",
        "baseUrl": "http://localhost", "reasoning": false,
        "cost": { "input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0 },
        "contextWindow": 200_000, "maxTokens": 4_000
    }))
    .expect("faux loop model")
}

/// A user who is always attached: every opened question is forwarded to the test.
struct AttachedUser {
    opened: tokio::sync::mpsc::UnboundedSender<Question>,
}

impl InteractionSurface for AttachedUser {
    fn user_available(&self) -> bool {
        true
    }

    fn persisted_todos(&self) -> Option<pa_types::todo::TodoList> {
        None
    }

    fn publish(&self, event: InteractionEvent) {
        if let InteractionEvent::QuestionOpened(question) = event {
            let _ = self.opened.send(question);
        }
    }
}

fn config(
    cwd: PathBuf,
    agent_dir: PathBuf,
    session: SessionManager,
    provider: &Arc<ScriptedProvider>,
    interaction: Option<Arc<InteractionHub>>,
) -> SessionEngineConfig {
    SessionEngineConfig {
        cwd,
        agent_dir,
        model: Some(scripted_model()),
        stream_fn: Some(provider.stream_fn()),
        session_manager: Some(session),
        interaction,
        daemonless: true,
        // A model that takes images: a note's image reaches it as an image block.
        model_info: Some(
            serde_json::from_value(json!({
                "id": "faux-1", "name": "Faux", "api": "test", "provider": "faux",
                "baseUrl": "http://localhost", "reasoning": false, "input": ["text", "image"],
                "cost": { "input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0 },
                "contextWindow": 200_000, "maxTokens": 4_000
            }))
            .expect("faux registry model"),
        ),
        ..SessionEngineConfig::default()
    }
}

/// One `eval` turn running `code`, then a closing text turn; returns the cell's output.
async fn run_cell(engine: &SessionEngine, provider: &ScriptedProvider, code: &str) -> String {
    let model = scripted_model();
    provider.push_turn(ScriptedTurn::Events(tool_call_turn_steps(
        &model,
        None,
        vec![(
            "call-1",
            pa_types::ai::KERNEL_TOOL_NAME,
            json!({ "code": code }),
        )],
    )));
    provider.push_text_turn("done");
    engine
        .prompt("go", PromptOptions::default())
        .await
        .expect("prompt");
    let state = engine.session.agent().state().await;
    state
        .messages
        .iter()
        .rev()
        .find_map(|message| match message {
            pa_agent::types::AgentMessage::Standard(pa_agent::types::Message::ToolResult(
                result,
            )) => Some(
                result
                    .content
                    .iter()
                    .filter_map(|block| match block {
                        pa_agent::types::ToolResultContent::Text(text) => Some(text.text.clone()),
                        pa_agent::types::ToolResultContent::Image(_) => None,
                    })
                    .collect::<Vec<_>>()
                    .join("\n"),
            ),
            _ => None,
        })
        .unwrap_or_default()
}

#[tokio::test(flavor = "multi_thread")]
async fn todo_and_ask_round_trip_through_a_real_kernel_and_survive_a_reload() {
    let dir = tempfile::tempdir().expect("temp dir");
    let agent_dir = dir.path().join("agent");
    let sessions_dir = agent_dir.join("sessions");
    std::fs::create_dir_all(&sessions_dir).expect("sessions dir");
    let cwd = dir.path().join("project");
    std::fs::create_dir_all(&cwd).expect("project dir");

    // Session one: a user is attached and answers the question.
    let mut session = SessionManager::in_memory(&cwd);
    let session_file = session.materialize_session_file(Some(sessions_dir.clone()));
    let (opened_tx, mut opened) = tokio::sync::mpsc::unbounded_channel();
    let hub = InteractionHub::with_surface(Arc::new(AttachedUser { opened: opened_tx }));
    let answering = tokio::spawn({
        let hub = Arc::clone(&hub);
        async move {
            let question = opened.recv().await.expect("a question opens");
            hub.answer(
                &question.id,
                QuestionReply::Answered {
                    values: FormValues {
                        answer: vec!["postgres".to_string()],
                        ..FormValues::default()
                    },
                },
            )
            .expect("the answer fits");
            question
        }
    });
    let provider = Arc::new(ScriptedProvider::new(scripted_model()));
    let engine = create_session(config(
        cwd.clone(),
        agent_dir.clone(),
        session,
        &provider,
        Some(Arc::clone(&hub)),
    ))
    .await
    .expect("create session one");
    let output = run_cell(
        &engine,
        &provider,
        "(define (show todos)
           (for-each (lambda (item)
                       (displayln (list (cdr (assq 'id item)) (cdr (assq 'status item))
                                        (cdr (assq 'text item)) (cond [(assq 'note item) => cdr] [else #f]))))
                     (cdr (assq 'items todos))))
         (define created (todo (list \"read the schema\" '((text . \"migrate\") (status . \"in_progress\")))))
         (define todos (todo '((id . \"1\") (status . \"done\") (note . \"3 tables\")) merge: #t))
         (define answer (ask \"Which database?\" (list \"sqlite\" \"postgres\") default: \"sqlite\"))
         (show todos)
         (displayln (list (cdr (assq 'status answer)) (cdr (assq 'answer answer))))",
    )
    .await;
    assert_eq!(
        output.trim(),
        "(1 done read the schema 3 tables)\n(2 in_progress migrate #f)\n(answered postgres)"
    );
    let asked = tokio::time::timeout(Duration::from_secs(5), answering)
        .await
        .expect("the answer task settles")
        .expect("the answer task");
    // The kernel mints the id; the rest is what the cell asked.
    assert_eq!(
        serde_json::to_value(&asked).expect("the question's wire form"),
        json!({ "id": asked.id, "text": "Which database?", "kind": "single",
                "choices": ["sqlite", "postgres"], "default": ["sqlite"], "allowOther": true })
    );
    engine.dispose_kernel().await;
    drop(engine);

    // Session two: the reopened file in a fresh kernel, nobody attached.
    let reopened = SessionManager::open(&cwd, &sessions_dir, &session_file);
    let provider = Arc::new(ScriptedProvider::new(scripted_model()));
    let engine = create_session(config(cwd, agent_dir, reopened, &provider, None))
        .await
        .expect("create session two");
    let output = run_cell(
        &engine,
        &provider,
        "(define (show todos)
           (for-each (lambda (item)
                       (displayln (list (cdr (assq 'id item)) (cdr (assq 'status item))
                                        (cdr (assq 'text item)) (cond [(assq 'note item) => cdr] [else #f]))))
                     (cdr (assq 'items todos))))
         (show (todo))
         (define started (clock))
         (define answer (ask \"Still there?\" (list \"yes\" \"no\") default: \"yes\" timeout: 600))
         (displayln (list (cdr (assq 'status answer)) (cdr (assq 'answer answer))
                          (< (- (clock) started) 5000)))",
    )
    .await;
    assert_eq!(
        output.trim(),
        "(1 done read the schema 3 tables)\n(2 in_progress migrate #f)\n(no_user yes #t)"
    );
    engine.dispose_kernel().await;
}

/// A form through a real kernel: `question` and `choice` build it, the surface sees one open
/// question carrying every question, and the cell reads each answer by its key in its own
/// form (a string, `#t`/`#f`, a deck's calls) with the user's notes; a
/// note's image comes back as its handle and reaches the model as an image block.
#[tokio::test(flavor = "multi_thread")]
async fn a_form_of_questions_round_trips_through_a_real_kernel() {
    let dir = tempfile::tempdir().expect("temp dir");
    let agent_dir = dir.path().join("agent");
    let cwd = dir.path().join("project");
    std::fs::create_dir_all(&cwd).expect("project dir");
    let (opened_tx, mut opened) = tokio::sync::mpsc::unbounded_channel();
    let hub = InteractionHub::with_surface(Arc::new(AttachedUser { opened: opened_tx }));
    let answering = tokio::spawn({
        let hub = Arc::clone(&hub);
        async move {
            let question = opened.recv().await.expect("a question opens");
            hub.answer(
                &question.id,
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
                            note: "later".to_string(),
                            images: vec![NoteImage {
                                mime_type: "image/png".to_string(),
                                data: ONE_PIXEL_PNG.to_string(),
                            }],
                            image_handles: Vec::new(),
                        }],
                    },
                },
            )
            .expect("the answers fit");
            question
        }
    });

    let provider = Arc::new(ScriptedProvider::new(scripted_model()));
    let engine = create_session(config(
        cwd.clone(),
        agent_dir,
        SessionManager::in_memory(&cwd),
        &provider,
        Some(Arc::clone(&hub)),
    ))
    .await
    .expect("create the session");
    let output = run_cell(&engine, &provider, FORM).await;
    // The note's image comes back as its handle, and reaches the model as an image block
    // after the cell's result, as `attach-image`'s does.
    let after_cell = provider
        .calls()
        .last()
        .expect("the closing request")
        .clone();
    let cell_result = serde_json::to_value(after_cell.messages.last().expect("the cell's result"))
        .expect("the result's wire form");
    let blocks: Vec<&str> = cell_result["content"]
        .as_array()
        .expect("the result's content")
        .iter()
        .filter_map(|block| block["type"].as_str())
        .collect();
    assert_eq!(
        (output.trim(), cell_result["role"].as_str(), blocks),
        (
            "answered\n((db . sqlite) (tests . #f) (files #t skip))\n((db pg later (image #1)))",
            Some("toolResult"),
            vec!["text", "image", "text", "text"],
        )
    );
    let asked = tokio::time::timeout(Duration::from_secs(5), answering)
        .await
        .expect("the answer task settles")
        .expect("the answer task");
    let mut wire = serde_json::to_value(&asked).expect("the question's wire form");
    wire["id"] = json!("<id>");
    assert_eq!(
        wire,
        json!({ "id": "<id>", "key": "db", "text": "Which database?", "kind": "single",
                "choices": [{ "value": "pg", "label": "Postgres", "description": "in compose" },
                            { "value": "sqlite", "label": "SQLite" }],
                "default": ["pg"], "allowOther": true,
                "more": [{ "key": "tests", "text": "Run the slow suite?", "kind": "yes_no",
                           "default": ["yes"] },
                         { "key": "files", "text": "Keep these files?", "kind": "deck",
                           "cards": ["a.rs", "b.rs"] }],
                "context": "The cache needs a store." })
    );
    engine.dispose_kernel().await;
}

/// With nobody attached, the same form settles at once as `no_user` with every question's
/// recommendation and no notes.
#[tokio::test(flavor = "multi_thread")]
async fn a_form_with_nobody_attached_settles_with_the_recommendations() {
    let dir = tempfile::tempdir().expect("temp dir");
    let agent_dir = dir.path().join("agent");
    let cwd = dir.path().join("project");
    std::fs::create_dir_all(&cwd).expect("project dir");
    let provider = Arc::new(ScriptedProvider::new(scripted_model()));
    let engine = create_session(config(
        cwd.clone(),
        agent_dir,
        SessionManager::in_memory(&cwd),
        &provider,
        None,
    ))
    .await
    .expect("create the headless session");
    let output = run_cell(&engine, &provider, FORM).await;
    assert_eq!(output.trim(), "no_user\n((db . pg) (tests . #t))\n()");
    engine.dispose_kernel().await;
}
