use std::sync::{Arc, Mutex};

use pa_agent::agent::{Agent, AgentInitialState, AgentOptions};
use pa_agent::scripted::{text_turn_steps, ScriptStep, ScriptedProvider, ScriptedTurn};
use pa_agent::stream::{AssistantMessageEvent, StreamFn};
use pa_agent::types::{Message, UserContent};
use serde_json::json;

use super::*;
use crate::interaction::InteractionHub;
use crate::session::manager::SessionManager;
use crate::session_engine::cost_limits::CostMeterSeed;
use crate::session_engine::rlm_usage::SessionUsageStore;
use crate::session_engine::telemetry::SessionCounters;
use crate::settings::manager::SettingsManager;

fn test_model() -> pa_agent::types::Model {
    serde_json::from_value(json!({
        "id": "m", "name": "m", "api": "openai-completions", "provider": "test",
        "baseUrl": "http://localhost", "reasoning": false, "input": ["text"],
        "cost": { "input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0 },
        "contextWindow": 100_000, "maxTokens": 8000
    }))
    .unwrap()
}

struct Fixture {
    provider: Arc<ScriptedProvider>,
    host: Arc<QueryHost>,
    facts: Arc<Mutex<Vec<QueryFact>>>,
    _agent: Arc<Agent>,
    _dir: tempfile::TempDir,
}

/// A session whose queries run on the scripted provider, behind `gate` when one is given.
fn fixture(gate: impl FnOnce(&SessionManager, StreamFn) -> StreamFn) -> Fixture {
    let provider = Arc::new(ScriptedProvider::new(test_model()));
    let agent = Arc::new(Agent::new(AgentOptions {
        session_id: Some("session-1".to_string()),
        initial_state: AgentInitialState {
            system_prompt: Some("main system prompt".to_string()),
            model: Some(test_model()),
            thinking_level: None,
            tools: Some(Vec::new()),
            messages: Some(Vec::new()),
        },
        stream_fn: Some(provider.stream_fn()),
        ..Default::default()
    }));
    let dir = tempfile::TempDir::new().unwrap();
    let manager = SessionManager::in_memory(dir.path());
    let stream_fn = gate(&manager, provider.stream_fn());
    let session = Arc::new(tokio::sync::Mutex::new(manager));
    let facts = Arc::new(Mutex::new(Vec::new()));
    let host = Arc::new(QueryHost::new(Some({
        let facts = Arc::clone(&facts);
        Arc::new(move |fact| facts.lock().unwrap().push(fact)) as QueryObserver
    })));
    host.bind(Querier::new(
        Arc::downgrade(&agent),
        stream_fn,
        Arc::new(SessionUsageStore(session)),
    ));
    Fixture {
        provider,
        host,
        facts,
        _agent: agent,
        _dir: dir,
    }
}

/// A query is one standalone request (the instruction, the context, the question; no tools, no
/// conversation) whose text answer comes back.
#[tokio::test]
async fn a_query_is_one_standalone_request_and_answers_its_text() {
    let fixture = fixture(|_, stream_fn| stream_fn);
    fixture.provider.push_text_turn("three");
    let answer = fixture
        .host
        .answer(&json!({"prompt": "How many items?", "context": "a, b, c"}))
        .await
        .map_err(|error| format!("{error:#}"));
    let calls = fixture.provider.calls();
    let sent: Vec<(Option<String>, usize, Vec<String>)> = calls
        .iter()
        .map(|call| {
            (
                call.system_prompt.clone(),
                call.tools.len(),
                call.messages
                    .iter()
                    .map(|message| match message {
                        Message::User(user) => match &user.content {
                            UserContent::Text(text) => text.clone(),
                            UserContent::Parts(_) => "parts".to_string(),
                        },
                        Message::Assistant(_) | Message::ToolResult(_) => "other".to_string(),
                    })
                    .collect(),
            )
        })
        .collect();
    assert_eq!(
        (answer, sent, fixture.facts.lock().unwrap().clone()),
        (
            Ok(json!({"text": "three"})),
            vec![(
                Some(QUERY_INSTRUCTION.to_string()),
                0,
                vec!["Context:\na, b, c\n\nQuestion: How many items?".to_string()]
            )],
            vec![QueryFact::Answered]
        )
    );
}

/// A session at its spending cap refuses the query before anything is sent, and the refusal is
/// the call's error: the first query's reply spends past the cap, the second is never sent.
#[tokio::test]
async fn a_capped_session_refuses_the_query_before_it_is_sent() {
    let settings = SettingsManager::in_memory(
        &serde_json::from_value(json!({ "costLimits": { "perSession": 1.0 } })).unwrap(),
    );
    let fixture = fixture(|manager, stream_fn| {
        CostMeterSeed::of(manager, &settings, std::path::Path::new("/nonexistent"))
            .gate(
                InteractionHub::headless(),
                Arc::new(SessionCounters::default()),
            )
            .wrap(stream_fn)
    });
    let mut steps = text_turn_steps(&test_model(), "spent");
    for step in &mut steps {
        if let ScriptStep::Event(event) = step {
            if let AssistantMessageEvent::Done { message, .. } = &mut **event {
                message.usage.cost.total = 1.5;
            }
        }
    }
    fixture.provider.push_turn(ScriptedTurn::Events(steps));
    fixture.provider.push_text_turn("never sent");
    let mut answers = Vec::new();
    for prompt in ["first", "second"] {
        answers.push(
            fixture
                .host
                .answer(&json!({ "prompt": prompt }))
                .await
                .map_err(|error| format!("{error:#}")),
        );
    }
    assert_eq!(
        (
            answers,
            fixture.provider.calls().len(),
            fixture.facts.lock().unwrap().clone()
        ),
        (
            vec![
                Ok(json!({"text": "spent"})),
                Err("rlm.query: Spending limit reached: $1.50 of $1.00 per session (costLimits.perSession). Raise it in settings to continue.".to_string()),
            ],
            1,
            vec![QueryFact::Answered, QueryFact::Failed]
        )
    );
}

#[test]
fn a_request_is_bounded_before_any_call() {
    let refused = |data: serde_json::Value| {
        parse_request(&data)
            .err()
            .map_or_else(String::new, |error| format!("{error:#}"))
    };
    assert_eq!(
        [
            refused(json!({"prompt": "  "})),
            refused(json!({"prompt": "q", "context": 3})),
            refused(json!({"prompt": "q", "maxTokens": 0})),
        ],
        [
            "rlm.query: the prompt must be a non-empty string".to_string(),
            "rlm.query: context must be a string, got 3".to_string(),
            "rlm.query: max-tokens: is a whole number from 1 to 32000".to_string(),
        ]
    );
}
