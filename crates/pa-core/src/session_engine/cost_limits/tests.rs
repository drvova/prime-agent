//! `costLimits` end to end through `create_session`, and a subagent held to its root's cap.

use std::sync::{Arc, Mutex};

use pa_agent::scripted::{text_turn_steps, ScriptStep, ScriptedProvider, ScriptedTurn};
use pa_agent::stream::{AssistantMessageEvent, LlmContext, StreamRequestOptions};
use pa_agent::types::{AgentMessage, AssistantMessage, Message, Model, StopReason};
use pa_types::notification::{KernelNotification, NotificationLevel};
use pa_types::todo::TodoList;

use super::CostMeterSeed;
use crate::interaction::{InteractionEvent, InteractionHub, InteractionSurface};
use crate::session::manager::{NewSessionOptions, SessionManager};
use crate::session_engine::engine::{create_session, SessionEngineConfig};
use crate::session_engine::telemetry::SessionCounters;
use crate::session_engine::PromptOptions;
use crate::settings::manager::SettingsManager;

/// Records every notice the session publishes.
#[derive(Default)]
struct Notices(Mutex<Vec<InteractionEvent>>);

impl InteractionSurface for Notices {
    fn user_available(&self) -> bool {
        true
    }

    fn publish(&self, event: InteractionEvent) {
        self.0.lock().unwrap().push(event);
    }

    fn persisted_todos(&self) -> Option<TodoList> {
        None
    }
}

fn model() -> Model {
    Model {
        id: "m".into(),
        name: "m".into(),
        api: "test".into(),
        provider: "test".into(),
        base_url: "http://localhost".into(),
        reasoning: false,
        cost: pa_agent::types::UsageCost::default(),
        context_window: 1_000,
        max_tokens: 100,
        max_tokens_explicit: false,
    }
}

/// A text reply that bills `cost` USD.
fn billed_turn(text: &str, cost: f64) -> ScriptedTurn {
    let mut steps = text_turn_steps(&model(), text);
    for step in &mut steps {
        if let ScriptStep::Event(event) = step {
            if let AssistantMessageEvent::Done { message, .. } = &mut **event {
                message.usage.cost.total = cost;
            }
        }
    }
    ScriptedTurn::Events(steps)
}

fn last_assistant(messages: &[AgentMessage]) -> AssistantMessage {
    messages
        .iter()
        .rev()
        .find_map(|message| match message {
            AgentMessage::Standard(Message::Assistant(assistant)) => Some(assistant.clone()),
            _ => None,
        })
        .expect("an assistant reply")
}

/// Four prompts of $0.45 each under `settings`: what reached the provider, the last reply's
/// stop and error, and the notices published.
async fn four_prompts(
    settings: serde_json::Value,
) -> (usize, (StopReason, Option<String>), Vec<InteractionEvent>) {
    let provider = Arc::new(ScriptedProvider::new(model()));
    for _ in 0..4 {
        provider.push_turn(billed_turn("ok", 0.45));
    }
    let tmp = tempfile::tempdir().unwrap();
    let cwd = tmp.path().join("project");
    let agent_dir = tmp.path().join("agent");
    std::fs::create_dir_all(&cwd).unwrap();
    std::fs::create_dir_all(&agent_dir).unwrap();
    std::fs::write(agent_dir.join("settings.json"), settings.to_string()).unwrap();
    let notices = Arc::new(Notices::default());
    let engine = create_session(SessionEngineConfig {
        cwd,
        agent_dir,
        model: Some(model()),
        stream_fn: Some(provider.stream_fn()),
        interaction: Some(InteractionHub::with_surface(
            Arc::clone(&notices) as Arc<dyn InteractionSurface>
        )),
        daemonless: true,
        ..Default::default()
    })
    .await
    .unwrap();
    for _ in 0..4 {
        let _ = engine.prompt("go", PromptOptions::default()).await;
        engine.session.agent().wait_for_idle().await;
    }
    let last = last_assistant(&engine.session.agent().state().await.messages);
    let notified = notices
        .0
        .lock()
        .unwrap()
        .iter()
        .filter(|event| matches!(event, InteractionEvent::Notified(_)))
        .cloned()
        .collect();
    (
        provider.calls().len(),
        (last.stop_reason, last.error_message),
        notified,
    )
}

/// Spend reaching `perSession` refuses the next request before it starts, with the cap's message;
/// the user was warned once on passing 80%.
#[tokio::test]
async fn a_session_past_its_cap_stops_before_the_next_request() {
    let outcome = four_prompts(serde_json::json!({ "costLimits": { "perSession": 1.0 } })).await;
    assert_eq!(
        outcome,
        (
            3,
            (
                StopReason::Error,
                Some(
                    "Spending limit reached: $1.35 of $1.00 per session (costLimits.perSession). Raise it in settings to continue."
                        .to_string()
                )
            ),
            vec![InteractionEvent::Notified(KernelNotification {
                message: "Spending passed 80% of its limit: $0.90 of $1.00 per session (costLimits.perSession). Model requests stop at the limit."
                    .to_string(),
                level: NotificationLevel::Warning,
            })],
        )
    );
}

/// Without `costLimits` every request runs and nothing is announced.
#[tokio::test]
async fn no_cap_leaves_every_request_running() {
    let outcome = four_prompts(serde_json::json!({})).await;
    assert_eq!(outcome, (4, (StopReason::Stop, None), Vec::new()));
}

/// A subagent's spend counts toward its root's `perSession` cap, and a capped root refuses its
/// subagent's next request.
#[tokio::test]
async fn a_subagent_is_held_to_its_roots_cap() {
    let tmp = tempfile::tempdir().unwrap();
    let mut root = SessionManager::persisted(tmp.path(), tmp.path());
    root.new_session(&NewSessionOptions::default());
    let mut child = SessionManager::persisted(tmp.path(), tmp.path());
    child.new_session(&NewSessionOptions {
        parent_session: root
            .get_session_file()
            .map(|path| path.display().to_string()),
        rlm_depth: Some(1),
        ..Default::default()
    });
    let settings = SettingsManager::in_memory(
        &serde_json::from_value(serde_json::json!({ "costLimits": { "perSession": 1.0 } }))
            .unwrap(),
    );
    let provider = Arc::new(ScriptedProvider::new(model()));
    provider.push_turn(billed_turn("child", 1.5));
    let gate = |session: &SessionManager| {
        CostMeterSeed::of(session, &settings, tmp.path())
            .gate(
                InteractionHub::headless(),
                Arc::new(SessionCounters::default()),
            )
            .wrap(provider.stream_fn())
    };
    let root_stream = gate(&root);
    let child_stream = gate(&child);
    let request = |stream: &pa_agent::stream::StreamFn| {
        stream(
            model(),
            LlmContext::default(),
            StreamRequestOptions::default(),
        )
    };
    let mut reply = request(&child_stream).await.unwrap();
    while reply.next_event().await.is_some() {}
    reply.result().await.unwrap();
    let refusals = [
        request(&root_stream)
            .await
            .err()
            .map(|error| error.to_string()),
        request(&child_stream)
            .await
            .err()
            .map(|error| error.to_string()),
    ];
    let refusal = "Spending limit reached: $1.50 of $1.00 per session (costLimits.perSession). Raise it in settings to continue.".to_string();
    assert_eq!(refusals, [Some(refusal.clone()), Some(refusal)]);
}

/// A session builds on its thread's 2 MiB stack, and a debug build keeps several copies of
/// `create_session`'s future there, deepest under the daemon's subagent build: the meter's seed
/// carried inline across its awaits grew each copy past what that stack holds, and a subagent's
/// build overflowed it. The seed rides the future as one box. Raising this budget needs a
/// subagent's build measured on its session thread (`scripts/check_ledger_liveness.py`).
#[test]
fn create_session_stays_within_its_stack_budget() {
    const BUDGET: usize = 62 * 1024;
    let future = create_session(SessionEngineConfig::default());
    let size = std::mem::size_of_val(&future);
    assert!(
        size <= BUDGET,
        "create_session's future is {size} bytes, over its {BUDGET}"
    );
}

/// A cell's sub-model query (`rlm-query`) goes through the session's meter: once the turn's
/// reply spent past `perSession`, the query is refused before anything is sent, and the refusal
/// is the cell's error.
#[tokio::test]
async fn a_cells_query_is_held_to_the_sessions_cap() {
    let provider = Arc::new(ScriptedProvider::new(model()));
    let mut steps = pa_agent::scripted::tool_call_turn_steps(
        &model(),
        None,
        vec![(
            "call-1",
            pa_types::ai::KERNEL_TOOL_NAME,
            serde_json::json!({ "code": "(guard (e [#t (to-string e)]) (rlm-query \"anything?\"))" }),
        )],
    );
    for step in &mut steps {
        if let ScriptStep::Event(event) = step {
            if let AssistantMessageEvent::Done { message, .. } = &mut **event {
                message.usage.cost.total = 1.5;
            }
        }
    }
    provider.push_turn(ScriptedTurn::Events(steps));
    // What an unmetered query would be answered with.
    provider.push_text_turn("an answer past the cap");
    let tmp = tempfile::tempdir().unwrap();
    let cwd = tmp.path().join("project");
    let agent_dir = tmp.path().join("agent");
    std::fs::create_dir_all(&cwd).unwrap();
    std::fs::create_dir_all(&agent_dir).unwrap();
    std::fs::write(
        agent_dir.join("settings.json"),
        serde_json::json!({ "costLimits": { "perSession": 1.0 } }).to_string(),
    )
    .unwrap();
    let engine = create_session(SessionEngineConfig {
        cwd,
        agent_dir,
        model: Some(model()),
        stream_fn: Some(provider.stream_fn()),
        daemonless: true,
        ..Default::default()
    })
    .await
    .unwrap();
    let _ = engine.prompt("go", PromptOptions::default()).await;
    engine.session.agent().wait_for_idle().await;
    let messages = serde_json::to_string(&engine.session.agent().state().await.messages).unwrap();
    assert_eq!(
        (
            provider.calls().len(),
            messages.contains(
                "rlm.query: Spending limit reached: $1.50 of $1.00 per session (costLimits.perSession)"
            ),
            messages.contains("an answer past the cap"),
        ),
        (1, true, false)
    );
}
