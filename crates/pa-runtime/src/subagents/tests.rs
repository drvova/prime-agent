//! Subagents as runtime sessions, on engines over pa-ai's faux provider:
//! a spawn opens the child's session, its `done` reaches the parent, a
//! collect waits for it (and ends with its cell), and a settle waits for it.

use std::collections::BTreeMap;
use std::num::NonZeroUsize;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use pa_core::session::manager::{get_session_file_path, SessionManager};
use pa_core::session_engine::rlm_host::{rlm_depth_limit_error, RlmSpawnRequest, RlmSubagentHost};
use pa_types::event_log::{AgentDone, AgentInput, EventId, NewEvent, TaskState, Topic, Trust};
use serde_json::{json, Value};

use pa_core::session_engine::agent_messaging::{
    create_agent_session_message_prompt, AgentFamilyRelationship, AgentMessageController,
    AgentMessageDeliveryStatus, AgentMessageKind, AgentMessagePromptPayload, AgentMessageReceipt,
    AgentMessageSendInput, DEFAULT_AGENT_MESSAGE_WAKE_BUDGET, DEFAULT_AGENT_MESSAGE_WAKE_WINDOW_MS,
};
use pa_core::session_engine::bash_notices::{KernelNotice, NoticeAdmission, NoticeDelivery};
use pa_core::session_engine::messages::{
    create_async_bash_quiet_message, QuietJob, ASYNC_BASH_QUIET_PREVIEW_LABEL,
};

use super::{
    kernel_notice_sink, DaemonFamily, Delivery, FamilyMessages, MessageSender, Node,
    SessionSubagents, Subagents,
};
use crate::bus::{Heard, Listener};
use crate::runtime::{Runtime, RuntimeOptions};
use crate::session::{
    BuiltSession, DriverEvents, Outbox, SessionBuilder, SessionSeams, SessionSpec, SettleAfter,
};
use crate::subscriptions::MemorySessionTree;

/// A subagent task whose model calls wait at the builder's [`Hold`].
const HOLD_TASK: &str = "hold on";

/// Where a subagent's model call over [`HOLD_TASK`] waits: it says it has started,
/// then waits for one permit, which it gives back. It counts the calls in it,
/// and the most there ever were at once.
struct Hold {
    entered: tokio::sync::Notify,
    release: tokio::sync::Semaphore,
    in_flight: tokio::sync::watch::Sender<usize>,
    most: std::sync::atomic::AtomicUsize,
}

/// Builds the print session's engine over `script.responses` and each
/// subagent's over `script.children.<its name>`, each on a faux provider of
/// its own, with the runtime's seams installed and the transcript under
/// `<cwd>/sessions`.
struct TreeBuilder {
    agent_dir: PathBuf,
    script: Value,
    hold: Arc<Hold>,
    /// The sessions it built an engine for, in order: a subagent by its
    /// name, the parent as `parent`.
    builds: Arc<std::sync::Mutex<Vec<String>>>,
    /// The messages of each model call a subagent made, as JSON.
    heard: Arc<std::sync::Mutex<Vec<String>>>,
}

impl SessionBuilder for TreeBuilder {
    #[expect(
        clippy::too_many_lines,
        reason = "the script, the stream's test seams and the engine's config read in build order"
    )]
    async fn build(
        &self,
        id: &str,
        spec: &SessionSpec,
        seams: SessionSeams,
    ) -> anyhow::Result<BuiltSession> {
        self.builds
            .lock()
            .unwrap()
            .push(spec.name.clone().unwrap_or_else(|| "parent".to_string()));
        let responses = match (&spec.subagent, &spec.name) {
            // An event worker is named for its run: every one answers the
            // script's `event-worker`.
            (Some(_), Some(name)) if name.starts_with("event-worker-") => {
                self.script["children"]["event-worker"].clone()
            }
            (Some(_), Some(name)) => self.script["children"][name].clone(),
            (Some(_), None) => anyhow::bail!("a subagent is spawned with its name"),
            (None, _) => self.script["responses"].clone(),
        };
        let parsed = pa_ai::faux::script::parse_faux_script(&json!({ "responses": responses }))
            .map_err(anyhow::Error::msg)?;
        let registration =
            pa_ai::faux::register_faux_provider(pa_ai::faux::RegisterFauxProviderOptions {
                api: Some(format!("faux-{id}")),
                models: Some(vec![parsed.model]),
                ..Default::default()
            });
        registration.set_responses(parsed.responses);
        let model = registration.get_model();
        let inner = pa_core::session_engine::provider_adapter::real_stream_fn(None, model.clone());
        // Only a subagent holds: its parent's messages carry the task too.
        let hold = spec.subagent.is_some().then(|| Arc::clone(&self.hold));
        let heard = spec.subagent.is_some().then(|| Arc::clone(&self.heard));
        // A subagent's replies cost what the script's `childCost` says.
        let billed = self.script["childCost"]
            .as_f64()
            .filter(|_| spec.subagent.is_some());
        let stream_fn: pa_agent::stream::StreamFn = Arc::new(move |model, context, options| {
            let messages = serde_json::to_string(&context.messages).unwrap_or_default();
            if let Some(heard) = &heard {
                heard.lock().unwrap().push(messages.clone());
            }
            let gate = hold.clone().filter(|_| messages.contains(HOLD_TASK));
            let inner = Arc::clone(&inner);
            Box::pin(async move {
                if let Some(gate) = gate {
                    gate.in_flight.send_modify(|running| {
                        *running += 1;
                        gate.most
                            .fetch_max(*running, std::sync::atomic::Ordering::SeqCst);
                    });
                    gate.entered.notify_one();
                    let permit = gate.release.acquire().await;
                    gate.in_flight.send_modify(|running| *running -= 1);
                    drop(permit?);
                }
                let stream = inner(model, context, options).await?;
                Ok(match billed {
                    Some(cost) => Box::new(Billed {
                        inner: stream,
                        cost,
                    }) as Box<dyn pa_agent::stream::ModelStream>,
                    None => stream,
                })
            })
        });
        let sessions = spec.cwd.join("sessions");
        let engine = Box::pin(pa_core::session_engine::engine::create_session(
            pa_core::session_engine::engine::SessionEngineConfig {
                on_late_sent_agent_message: Some(seams.on_late_sent_agent_message),
                semantic_edges: None,
                cron_store: None,
                steering_mode: None,
                follow_up_mode: None,
                image_model_router: None,
                telemetry: None,
                cwd: spec.cwd.clone(),
                agent_dir: self.agent_dir.clone(),
                mcp_manager: None,
                model: pa_core::session_engine::provider_adapter::json_round_trip(&model),
                thinking_level: None,
                stream_fn: Some(stream_fn),
                tools: Vec::new(),
                custom_system_prompt: None,
                prompt_guidelines: Vec::new(),
                generic_mcp_servers: Vec::new(),
                allow_recursion: None,
                session_manager: Some(SessionManager::open(
                    &spec.cwd,
                    &sessions,
                    &get_session_file_path(&sessions, id),
                )),
                extra_host_handlers: Some(seams.host_handlers),
                conversation_log_path: None,
                additional_skill_paths: Vec::new(),
                additional_prompt_paths: Vec::new(),
                extra_builtin_skill_overrides: Vec::new(),
                rlm_subagent_host: Some(seams.subagents),
                rlm_usage_store: None,
                progress_note_emit: None,
                interaction: None,
                rlm_depth: spec.subagent.as_ref().map(|subagent| subagent.depth),
                daemonless: true,
                model_info: Some(model.clone()),
                prewarm_kernel: Some(true),
                on_background_work_settled: Some(Arc::clone(&seams.bash_wake)),
                bash_notice_wake: None,
                kernel_notice_sink: Some(seams.kernel_notices),
                call_policy: Some(seams.call_policy),
                queued_goal_context_purge: None,
                queued_steering_probe: None,
                should_stop_after_turn: None,
            },
        ))
        .await?;
        Ok(BuiltSession {
            engine: Arc::new(engine),
            model,
            api_key: None,
            provider_target: Arc::default(),
            agent_dir: self.agent_dir.clone(),
            events: DriverEvents::Stream,
            autonomous: None,
            queue_modes: crate::session::QueueModes::Built,
            model_fallback_message: None,
        })
    }
}

/// A reply stream whose message costs `cost` USD.
struct Billed {
    inner: Box<dyn pa_agent::stream::ModelStream>,
    cost: f64,
}

impl pa_agent::stream::ModelStream for Billed {
    fn next_event(
        &mut self,
    ) -> pa_agent::BoxFut<'_, Option<pa_agent::stream::AssistantMessageEvent>> {
        self.inner.next_event()
    }

    fn result(
        &mut self,
    ) -> pa_agent::BoxFut<'_, anyhow::Result<pa_agent::types::AssistantMessage>> {
        Box::pin(async move {
            let mut message = self.inner.result().await?;
            message.usage.cost.total = self.cost;
            Ok(message)
        })
    }

    fn close(&mut self) {
        self.inner.close();
    }
}

/// A runtime with one open session (the parent) over `script`.
struct Bed {
    runtime: Runtime<TreeBuilder>,
    listener: Listener,
    parent: String,
    cwd: PathBuf,
    hold: Arc<Hold>,
    builds: Arc<std::sync::Mutex<Vec<String>>>,
    heard: Arc<std::sync::Mutex<Vec<String>>>,
    _dir: tempfile::TempDir,
}

async fn bed(script: Value) -> Bed {
    let dir = tempfile::TempDir::new().unwrap();
    let agent_dir = dir.path().join("agent");
    std::fs::create_dir_all(&agent_dir).unwrap();
    let mut settings = json!({ "compaction": { "enabled": false } });
    // A script's `costLimits` are the agent's, and so are its `settings`.
    if script.get("costLimits").is_some() {
        settings["costLimits"] = script["costLimits"].clone();
    }
    for (key, value) in script["settings"].as_object().into_iter().flatten() {
        settings[key] = value.clone();
    }
    std::fs::write(agent_dir.join("settings.json"), settings.to_string()).unwrap();
    let cwd = dir.path().join("work");
    std::fs::create_dir_all(&cwd).unwrap();
    let parent = SessionSpec {
        cwd,
        ..SessionSpec::default()
    };
    bed_in(dir, script, parent).await
}

/// A runtime over the agent dir and work dir in `dir` (see [`bed`]) with
/// the session `parent` open as the parent.
async fn bed_in(dir: tempfile::TempDir, script: Value, parent: SessionSpec) -> Bed {
    let agent_dir = dir.path().join("agent");
    let cwd = parent.cwd.clone();
    let builds = Arc::default();
    let heard = Arc::default();
    let hold = Arc::new(Hold {
        entered: tokio::sync::Notify::new(),
        release: tokio::sync::Semaphore::new(0),
        in_flight: tokio::sync::watch::Sender::new(0),
        most: std::sync::atomic::AtomicUsize::new(0),
    });
    let runtime = Runtime::open(
        &agent_dir,
        RuntimeOptions {
            builder: TreeBuilder {
                agent_dir: agent_dir.clone(),
                script,
                hold: Arc::clone(&hold),
                builds: Arc::clone(&builds),
                heard: Arc::clone(&heard),
            },
            spare_kernels: 1,
            // As the daemon's: a bound here would hold a parent's task
            // while its children's tasks wait behind it.
            max_concurrent_runs: NonZeroUsize::MAX,
            listener_capacity: NonZeroUsize::new(4096).unwrap(),
            cwd: cwd.clone(),
            sessions: Vec::new(),
            hidden_env: std::collections::BTreeSet::new(),
        },
    )
    .await
    .unwrap();
    let listener = runtime.listen();
    let parent = runtime.create_session(parent).await.unwrap();
    Bed {
        runtime,
        listener,
        parent,
        cwd,
        hold,
        builds,
        heard,
        _dir: dir,
    }
}

impl Bed {
    /// Publishes `text` as the parent's input; the input event's id.
    async fn input(&self, text: &str) -> EventId {
        self.runtime
            .publish(NewEvent {
                topic: Topic::new(format!("agent/{}/input", self.parent)).unwrap(),
                source: "test".to_string(),
                session: Some(self.parent.clone()),
                payload: serde_json::to_value(AgentInput {
                    text: text.to_string(),
                    images: Vec::new(),
                    priority: None,
                })
                .unwrap(),
                trust: Trust::Owner,
                cause: None,
                reply: None,
            })
            .await
            .unwrap()
            .event
            .id
    }

    /// The parent's stream payloads up to its next `done`, and the `done`.
    async fn until_done(&mut self) -> (Vec<Value>, AgentDone) {
        until_done_of(&mut self.listener, &self.parent).await
    }

    /// The node of the session `id`.
    fn node(&self, id: &str) -> Arc<Node> {
        self.runtime
            .subagents()
            .node(id)
            .expect("the session is open")
    }

    /// The parent's children's nodes, by name.
    async fn kids(&self) -> BTreeMap<String, Arc<Node>> {
        self.node(&self.parent)
            .children
            .lock()
            .await
            .iter()
            .map(|child| {
                let name = child.node.session_name().expect("a spawned child is named");
                (name, Arc::clone(&child.node))
            })
            .collect()
    }

    /// `from`'s agent message `text` to the session `to`, and its receipt.
    async fn send(&self, from: &Arc<Node>, to: &str, text: &str) -> AgentMessageReceipt {
        FamilyMessages(Arc::clone(from))
            .send_agent_message(AgentMessageSendInput {
                target: to.to_string(),
                message: text.to_string(),
                receiver_role: None,
                kind: AgentMessageKind::Direct,
            })
            .await
            .unwrap()
    }

    /// Finishes the parent's run, closes the runtime, and reads the parent's
    /// transcript.
    async fn close(self) -> Vec<Value> {
        self.runtime.finish(&self.parent).await.unwrap();
        self.runtime.shutdown().await;
        entries(&self.cwd, &self.parent)
    }
}

/// The transcript entries of the session `id` working in `cwd`.
fn entries(cwd: &std::path::Path, id: &str) -> Vec<Value> {
    let sessions = cwd.join("sessions");
    SessionManager::open(cwd, &sessions, &get_session_file_path(&sessions, id))
        .get_entries()
        .iter()
        .map(|entry| serde_json::to_value(entry).unwrap())
        .collect()
}

/// `session`'s stream payloads up to its next `done` that `listener` hears,
/// and the `done`; other sessions' events are passed over.
async fn until_done_of(listener: &mut Listener, session: &str) -> (Vec<Value>, AgentDone) {
    let stream = format!("agent/{session}/stream");
    let done = format!("agent/{session}/done");
    let mut payloads = Vec::new();
    loop {
        let event = heard(listener).await;
        if event.event.topic.as_str() == stream {
            payloads.push(event.event.payload.clone());
        } else if event.event.topic.as_str() == done {
            return (
                payloads,
                serde_json::from_value(event.event.payload.clone()).unwrap(),
            );
        }
    }
}

/// The payload of the next event on `topic` that `listener` hears.
async fn payload_on(listener: &mut Listener, topic: &str) -> Value {
    loop {
        let event = heard(listener).await;
        if event.event.topic.as_str() == topic {
            return event.event.payload.clone();
        }
    }
}

/// The next event `listener` hears.
async fn heard(listener: &mut Listener) -> Arc<pa_types::event_log::Event> {
    let heard = tokio::time::timeout(Duration::from_secs(60), listener.recv())
        .await
        .expect("the runtime publishes")
        .expect("the bus is open");
    let Heard::Event(event) = heard else {
        panic!("the listener lagged");
    };
    event
}

fn eval_cell(code: &str) -> Value {
    json!({ "content": [{ "type": "toolCall", "id": "cell", "name": "eval", "arguments": { "code": code } }] })
}

/// The parent's turn: spawns `kid` with `task`, then ends.
fn spawn_kid(task: &str) -> Value {
    eval_cell(&format!("(rlm-spawn \"{task}\" name: \"kid\")"))
}

/// A spawned child runs its task as its own session, and its `done`
/// delivers today's no-reply notice to the parent, whose settle runs it.
#[tokio::test]
async fn a_spawned_childs_done_delivers_its_notice_to_the_parent() {
    let bed = bed(json!({
        "responses": [spawn_kid("run the task"), { "text": "WAITING" }, { "text": "PARENT DONE" }],
        "children": { "kid": [{ "text": "kid finished" }] },
    }))
    .await;
    let input = bed.input("delegate").await;
    bed.runtime
        .settle(&bed.parent, SettleAfter::Task(input))
        .await
        .unwrap();
    let notices: Vec<Value> = bed
        .close()
        .await
        .into_iter()
        .filter(|entry| entry["customType"] == "rlm_child_terminal_notice")
        .map(|entry| entry["content"].clone())
        .collect();
    assert_eq!(
        notices,
        [json!(
            "[child-exited: no-reply child:kid]\n\nLast assistant text: kid finished"
        )]
    );
}

/// A subagent whose turn stops with an open todo item is reminded of it, and the reminder
/// continues the subagent's own run: its next turn closes the item and its last text is what
/// its notice brings the parent, whose transcript holds no reminder.
#[tokio::test]
async fn a_subagents_todo_reminder_continues_the_subagent_not_its_parent() {
    let bed = bed(json!({
        "responses": [spawn_kid("run the task"), { "text": "WAITING" }, { "text": "PARENT DONE" }],
        "children": { "kid": [
            eval_cell("(todo (list \"step\"))"),
            { "text": "kid stopped" },
            eval_cell("(todo '(((task . \"step\") (status . \"done\"))) merge: #t)"),
            { "text": "kid finished" },
        ] },
    }))
    .await;
    let input = bed.input("delegate").await;
    bed.runtime
        .settle(&bed.parent, SettleAfter::Task(input))
        .await
        .unwrap();
    let kid = bed.kids().await["kid"].session_id.clone();
    let cwd = bed.cwd.clone();
    let parent = bed.close().await;
    let reminders = |entries: &[Value]| -> Vec<Value> {
        entries
            .iter()
            .filter(|entry| entry["customType"] == "todo_reminder")
            .map(|entry| entry["details"].clone())
            .collect()
    };
    let notices: Vec<Value> = parent
        .iter()
        .filter(|entry| entry["customType"] == "rlm_child_terminal_notice")
        .map(|entry| entry["content"].clone())
        .collect();
    assert_eq!(
        (reminders(&entries(&cwd, &kid)), reminders(&parent), notices),
        (
            vec![json!({ "reason": "turn_end", "attempt": 1, "max": 3 })],
            Vec::new(),
            vec![json!(
                "[child-exited: no-reply child:kid]\n\nLast assistant text: kid finished"
            )],
        )
    );
}

/// Each status a child reaches is published once on its parent's stream as
/// the old worker's `rlm_child_update`, its roster row as the child.
#[tokio::test]
async fn a_childs_status_changes_reach_the_parents_stream_once_each() {
    let mut bed = bed(json!({
        "responses": [spawn_kid("run the task"), { "text": "WAITING" }, { "text": "PARENT DONE" }],
        "children": { "kid": [{ "text": "kid finished" }] },
    }))
    .await;
    let input = bed.input("delegate").await;
    bed.runtime
        .settle(&bed.parent, SettleAfter::Task(input))
        .await
        .unwrap();
    let stream = format!("agent/{}/stream", bed.parent);
    let mut updates = Vec::new();
    while updates.last().map(|(_, status)| status) != Some(&json!("done")) {
        let event = heard(&mut bed.listener).await;
        let payload = &event.event.payload;
        if event.event.topic.as_str() == stream && payload["type"] == "rlm_child_update" {
            updates.push((
                payload["child"]["sessionName"].clone(),
                payload["child"]["status"].clone(),
            ));
        }
    }
    assert_eq!(
        updates,
        [
            (json!("kid"), json!("running")),
            (json!("kid"), json!("done"))
        ]
    );
    bed.close().await;
}

/// A session at its depth bound refuses a spawn with the shared error.
#[tokio::test]
async fn a_spawn_at_the_depth_bound_is_refused() {
    let (outbox, _outgoing) = Outbox::channel();
    let tree = Arc::new(Subagents::new(outbox, MemorySessionTree::default()));
    let node = Arc::new(Node::new(
        &tree,
        "deep".to_string(),
        &SessionSpec::default(),
        /*depth*/ 1,
        pa_core::session_engine::rlm_depth::DepthBound::Fixed(1),
        /*parent*/ None,
    ));
    let refused = SessionSubagents(node)
        .spawn(RlmSpawnRequest {
            prompt: "go deeper".to_string(),
            name: None,
            model: None,
            thinking: None,
            cwd: None,
            spawned_by_request_id: None,
            settle_notice: pa_core::session_engine::rlm_host::SettleNotice::Deliver,
        })
        .await
        .map(|handle| handle.rlm_child_id)
        .map_err(|error| format!("{error:#}"));
    assert_eq!(refused, Err(format!("{:#}", rlm_depth_limit_error(1, 1))));
}

/// A local read-only worker's kernel reads files under its directory and
/// nothing else: its write, its command, its web read and its spawn are each
/// refused naming the worker, as a read outside its directory is, though the
/// task it runs is its owner's.
#[tokio::test]
async fn a_read_only_workers_kernel_only_reads_under_its_directory() {
    let dir = tempfile::TempDir::new().unwrap();
    let outside = dir.path().join("outside.txt");
    std::fs::write(&outside, "the outside secret\n").unwrap();
    let mut bed = bed(json!({
        "responses": [],
        "children": { "worker": [
            eval_cell("(fs-write \"made.txt\" \"written\")"),
            eval_cell("(bash \"echo ran > ran.txt\")"),
            eval_cell("(web-read \"https://example.invalid/\")"),
            eval_cell("(rlm-spawn \"go deeper\" name: \"deeper\")"),
            eval_cell("(cdr (assq 'text (fs-read \"inside.txt\")))"),
            eval_cell(&format!("(fs-read {:?})", outside.to_string_lossy())),
            { "text": "read" },
        ] },
    }))
    .await;
    std::fs::write(bed.cwd.join("inside.txt"), "the inside text\n").unwrap();
    super::host::spawn_child(
        bed.node(&bed.parent),
        RlmSpawnRequest {
            prompt: "read the files".to_string(),
            name: Some("worker".to_string()),
            model: None,
            thinking: None,
            cwd: None,
            spawned_by_request_id: None,
            settle_notice: pa_core::session_engine::rlm_host::SettleNotice::Withheld,
        },
        crate::SubagentReach::ReadOnly(crate::WorkerReach::Local),
    )
    .await
    .unwrap();
    let worker = bed.kids().await["worker"].session_id.clone();
    until_done_of(&mut bed.listener, &worker).await;
    let answers: Vec<String> = entries(&bed.cwd, &worker)
        .iter()
        .filter(|entry| entry["message"]["role"] == "toolResult")
        .map(|entry| entry["message"]["content"].to_string())
        .collect();
    let refused = |call: &str| format!("refused for a read-only worker: {call}");
    assert_eq!(
        (
            answers.len(),
            answers[0].contains(&refused("fs-write")),
            answers[1].contains(&refused("bash")),
            answers[2].contains(&refused("web.read")),
            answers[3].contains(&refused("rlm.run")),
            answers[4].contains("the inside text"),
            answers[5].contains(&refused("fs.read")),
            answers[5].contains("the outside secret"),
            bed.cwd.join("made.txt").exists() || bed.cwd.join("ran.txt").exists(),
        ),
        (6, true, true, true, true, true, true, false, false),
        "{answers:#?}"
    );
    bed.runtime.shutdown().await;
}

/// A web read-only worker reads the web on its domains and nothing of the
/// session: its file read, its context page and its history read are each
/// refused naming the worker, as a page off its domains is.
#[tokio::test]
async fn a_web_workers_kernel_reads_no_file_and_only_its_domains() {
    let mut bed = bed(json!({
        "responses": [],
        "children": { "worker": [
            eval_cell("(fs-read \"inside.txt\")"),
            eval_cell("(output-read \"out:0123456789\")"),
            eval_cell("(history-read)"),
            eval_cell("(web-read \"https://elsewhere.invalid/\")"),
            eval_cell("(web-read \"https://docs.example.invalid/\")"),
            { "text": "read" },
        ] },
    }))
    .await;
    std::fs::write(bed.cwd.join("inside.txt"), "the inside text\n").unwrap();
    super::host::spawn_child(
        bed.node(&bed.parent),
        RlmSpawnRequest {
            prompt: "read the web".to_string(),
            name: Some("worker".to_string()),
            model: None,
            thinking: None,
            cwd: None,
            spawned_by_request_id: None,
            settle_notice: pa_core::session_engine::rlm_host::SettleNotice::Withheld,
        },
        crate::SubagentReach::ReadOnly(crate::WorkerReach::Web {
            domains: vec!["example.invalid".to_string()],
        }),
    )
    .await
    .unwrap();
    let worker = bed.kids().await["worker"].session_id.clone();
    until_done_of(&mut bed.listener, &worker).await;
    let answers: Vec<String> = entries(&bed.cwd, &worker)
        .iter()
        .filter(|entry| entry["message"]["role"] == "toolResult")
        .map(|entry| entry["message"]["content"].to_string())
        .collect();
    let refused = |call: &str| format!("refused for a read-only worker: {call}");
    assert_eq!(
        (
            answers.len(),
            answers[0].contains(&refused("fs-read")),
            answers[0].contains("the inside text"),
            answers[1].contains("refused for a read-only worker: ctx."),
            answers[2].contains("refused for a read-only worker"),
            answers[3].contains(&refused("web.read")),
            answers[4].contains("refused for"),
        ),
        (5, true, false, true, true, true, false),
        "{answers:#?}"
    );
    bed.runtime.shutdown().await;
}

/// A read-only worker the spawn ledger reopens after its daemon stopped
/// keeps its reach: woken in the next runtime, its write is still refused.
#[tokio::test]
async fn a_reopened_read_only_worker_keeps_its_reach() {
    let worker = json!([
        eval_cell("(fs-write \"made.txt\" \"written\")"),
        { "text": "tried" },
    ]);
    let mut first = bed(json!({
        "responses": [{ "text": "HELLO" }],
        "children": { "worker": worker },
    }))
    .await;
    let family = |bed: &Bed| {
        // The bed's agent dir sits beside its work dir.
        let agent_dir = bed.cwd.parent().expect("a work dir").join("agent");
        bed.runtime.subagents().attach_daemon(DaemonFamily::new(
            &agent_dir,
            &bed.cwd.join("sessions"),
            Arc::new(|_: &str| {}),
        ));
    };
    family(&first);
    // A turn first: the parent's transcript is what the worker's edge names.
    first.input("hello").await;
    first.until_done().await;
    super::host::spawn_child(
        first.node(&first.parent),
        RlmSpawnRequest {
            prompt: "read the files".to_string(),
            name: Some("worker".to_string()),
            model: None,
            thinking: None,
            cwd: None,
            spawned_by_request_id: None,
            settle_notice: pa_core::session_engine::rlm_host::SettleNotice::Withheld,
        },
        crate::SubagentReach::ReadOnly(crate::WorkerReach::Local),
    )
    .await
    .unwrap();
    let worker_id = first.kids().await["worker"].session_id.clone();
    until_done_of(&mut first.listener, &worker_id).await;
    // The daemon stops with the worker's edge still live, as a crash leaves it.
    let Bed {
        runtime,
        parent,
        cwd,
        _dir: dir,
        ..
    } = first;
    runtime.shutdown().await;

    let second = bed_in(
        dir,
        json!({ "responses": [], "children": { "worker": worker } }),
        SessionSpec {
            id: Some(parent.clone()),
            cwd,
            ..SessionSpec::default()
        },
    )
    .await;
    family(&second);
    second
        .runtime
        .subagents()
        .reopen_children(&parent)
        .await
        .unwrap();
    let kids = second.kids().await;
    let mut listener = second.runtime.listen();
    second
        .send(
            &second.node(&parent),
            &kids["worker"].session_id,
            "try again",
        )
        .await;
    until_done_of(&mut listener, &kids["worker"].session_id).await;
    let answers: Vec<String> = entries(&second.cwd, &kids["worker"].session_id)
        .iter()
        .filter(|entry| entry["message"]["role"] == "toolResult")
        .map(|entry| entry["message"]["content"].to_string())
        .collect();
    assert_eq!(
        (
            answers.len(),
            answers
                .iter()
                .all(|answer| answer.contains("refused for a read-only worker: fs-write")),
            second.cwd.join("made.txt").exists(),
        ),
        (2, true, false),
        "{answers:#?}"
    );
    second.runtime.shutdown().await;
}

/// A collect in the parent's cell returns the child's answer once the
/// child settles.
#[tokio::test]
async fn a_collect_returns_once_the_child_settles() {
    let mut bed = bed(json!({
        "responses": [
            eval_cell(
                "(rlm-spawn \"answer\" name: \"kid\") \
                 (cdr (assq 'answer_text (car (job-wait (list \"kid\") 60))))",
            ),
            { "text": "COLLECTED" },
        ],
        "children": { "kid": [{ "text": "kid answered" }] },
    }))
    .await;
    bed.input("collect").await;
    let (stream, done) = bed.until_done().await;
    assert_eq!(done.outcome, TaskState::Done);
    let answers: Vec<Value> = stream
        .iter()
        .filter(|payload| payload["type"] == "tool_execution_end")
        .map(|payload| payload["result"]["details"]["result"].clone())
        .collect();
    assert_eq!(answers, [json!("\"kid answered\"")]);
    bed.close().await;
}

/// A child's `done` update is on its parent's stream before a collect that
/// saw it settle returns: the parent's cell never reports a settled child
/// the roster still shows running.
#[tokio::test(flavor = "multi_thread")]
async fn a_childs_done_reaches_the_parents_stream_before_its_collect_returns() {
    let mut bed = bed(json!({
        "responses": [
            eval_cell("(rlm-spawn \"answer\" name: \"kid\") (job-wait (list \"kid\") 60)"),
            { "text": "COLLECTED" },
        ],
        "children": { "kid": [{ "text": "kid answered" }] },
    }))
    .await;
    bed.input("collect").await;
    let (stream, _) = bed.until_done().await;
    let order: Vec<Value> = stream
        .iter()
        .filter_map(|payload| match payload["type"].as_str() {
            Some("rlm_child_update") => Some(payload["child"]["status"].clone()),
            Some("tool_execution_end") => Some(json!("tool_execution_end")),
            _ => None,
        })
        .collect();
    assert_eq!(
        order,
        [json!("running"), json!("done"), json!("tool_execution_end")]
    );
    bed.close().await;
}

/// A collect waiting on a child that never settles ends with its cell: the
/// cancelled task ends long before the collect's deadline.
#[tokio::test]
async fn a_collect_ends_with_its_cancelled_cell() {
    let mut bed = bed(json!({
        "responses": [
            eval_cell(&format!(
                "(rlm-spawn \"{HOLD_TASK}\" name: \"kid\") (job-wait (list \"kid\") 600)"
            )),
            { "text": "never read" },
        ],
        "children": { "kid": [{ "text": "kid released" }] },
    }))
    .await;
    bed.input("collect").await;
    // The child is running (its model call waits): the parent's cell has
    // spawned it and goes on to its collect.
    bed.hold.entered.notified().await;
    bed.runtime.cancel(&bed.parent).await.unwrap();
    let (_, done) = tokio::time::timeout(Duration::from_secs(30), bed.until_done())
        .await
        .expect("the cancelled cell's collect ends with it");
    assert_eq!(done.outcome, TaskState::Cancelled);
    bed.hold.release.add_permits(1);
    bed.close().await;
}

/// A settle waits for an unsettled child: it answers once the child's
/// notice has run as the parent's turn.
#[tokio::test]
async fn a_settle_waits_for_an_unsettled_child() {
    let mut bed = bed(json!({
        "responses": [spawn_kid(HOLD_TASK), { "text": "WAITING" }, { "text": "PARENT DONE" }],
        "children": { "kid": [{ "text": "kid finished" }] },
    }))
    .await;
    bed.input("delegate").await;
    let (_, done) = bed.until_done().await;
    assert_eq!(done.outcome, TaskState::Done);
    // Queued while the child's model call is held: a settle that did not
    // wait for it would answer with the parent's "WAITING".
    let settle = bed.runtime.settle(&bed.parent, SettleAfter::Queued);
    bed.hold.entered.notified().await;
    bed.hold.release.add_permits(1);
    let settled = settle.await.unwrap().expect("the run settled");
    assert_eq!(
        settled
            .terminal
            .primary
            .and_then(|primary| primary.stdout_text()),
        Some("PARENT DONE".to_string())
    );
    bed.close().await;
}

/// A late receipt on a child holds its ancestors' rest from its admission
/// (waking an armed scan) until it is recorded, and a failed record
/// reaches the ancestors' drives as their error.
#[tokio::test]
async fn a_childs_late_receipt_holds_and_wakes_its_ancestors() {
    let (outbox, _outgoing) = Outbox::channel();
    let tree = Arc::new(Subagents::new(outbox, MemorySessionTree::default()));
    let bound = pa_core::session_engine::rlm_depth::DepthBound::Fixed(2);
    let root = Arc::new(Node::new(
        &tree,
        "root".to_string(),
        &SessionSpec::default(),
        /*depth*/ 0,
        bound,
        /*parent*/ None,
    ));
    let child = Arc::new(Node::new(
        &tree,
        "child".to_string(),
        &SessionSpec::default(),
        /*depth*/ 1,
        bound,
        Some(Arc::downgrade(&root)),
    ));
    let admitted = root.activity.notified();
    tokio::pin!(admitted);
    admitted.as_mut().enable();
    super::late_sent_agent_message_sink(&child)(
        "call-1",
        pa_core::kernel::shared::KernelSentAgentMessage {
            id: "agentmsg_1".to_string(),
            message: "Ping.".to_string(),
            delivery_status: pa_core::kernel::shared::SentDeliveryStatus::Delivered,
            receiver_role: Some(pa_core::kernel::shared::ReceiverRole::Parent),
            target: pa_core::kernel::shared::SentAgentMessageTarget {
                active_session_id: "a1".to_string(),
                session_id: "s1".to_string(),
                session_name: None,
            },
        },
    );
    assert!(super::has_unsettled_rlm_work(&root).await);
    assert!(
        tokio::time::timeout(Duration::ZERO, admitted).await.is_ok(),
        "the receipt's admission wakes an armed scan before it is recorded"
    );
    let recorded = root.activity.notified();
    tokio::pin!(recorded);
    recorded.as_mut().enable();
    tokio::time::timeout(Duration::from_secs(5), recorded)
        .await
        .expect("the record wakes the ancestor");
    assert_eq!(
        (
            root.pending_receipts
                .load(std::sync::atomic::Ordering::SeqCst),
            crate::lock(&root.late_receipt_error).clone(),
        ),
        (
            0,
            Some("late receipt arrived without a live session engine".to_string())
        )
    );
}

/// An agent message to an idle sibling wakes it: it is delivered, and the
/// sibling's next task runs over today's `agent_message` row.
#[tokio::test]
async fn an_inbox_message_wakes_an_idle_sibling_with_todays_row() {
    let bed = bed(json!({
        "responses": [
            eval_cell("(rlm-spawn \"go\" name: \"a\") (rlm-spawn \"go\" name: \"b\")"),
            { "text": "WAITING" },
            { "text": "PARENT" },
            { "text": "PARENT" },
        ],
        "children": {
            "a": [{ "text": "a done" }],
            "b": [{ "text": "b done" }, { "text": "b heard a" }],
        },
    }))
    .await;
    let input = bed.input("delegate").await;
    bed.runtime
        .settle(&bed.parent, SettleAfter::Task(input))
        .await
        .unwrap();
    let kids = bed.kids().await;
    let (a, b) = (&kids["a"], &kids["b"]);
    let mut listener = bed.runtime.listen();
    let receipt = bed.send(a, &b.session_id, "ping from a").await;
    let (_, done) = until_done_of(&mut listener, &b.session_id).await;
    let rows: Vec<Value> = entries(&bed.cwd, &b.session_id)
        .into_iter()
        .filter(|entry| entry["customType"] == "agent_message")
        .map(|entry| entry["content"].clone())
        .collect();
    assert_eq!(
        (receipt.delivery_status, done.outcome, rows),
        (
            AgentMessageDeliveryStatus::Delivered,
            TaskState::Done,
            vec![
                json!("[task from parent]\n\ngo"),
                json!(create_agent_session_message_prompt(
                    &AgentMessagePromptPayload {
                        message: "ping from a".to_string(),
                        sender_name: "a".to_string(),
                        from_relationship: Some(AgentFamilyRelationship::Sibling),
                    }
                )),
            ]
        )
    );
    bed.close().await;
}

/// One sender wakes an idle receiver at most the budget's times in the
/// window: the next message is refused with `wake_refused` and when to
/// retry, and is not delivered.
#[tokio::test]
async fn the_wake_past_the_budget_of_an_idle_receiver_is_refused() {
    let mut kid = vec![json!({ "text": "kid done" })];
    kid.extend(std::iter::repeat_n(
        json!({ "text": "heard" }),
        DEFAULT_AGENT_MESSAGE_WAKE_BUDGET + 1,
    ));
    let bed = bed(json!({
        "responses": [spawn_kid("start"), { "text": "WAITING" }, { "text": "PARENT" }],
        "children": { "kid": kid },
    }))
    .await;
    let input = bed.input("delegate").await;
    bed.runtime
        .settle(&bed.parent, SettleAfter::Task(input))
        .await
        .unwrap();
    let parent = bed.node(&bed.parent);
    let kid = Arc::clone(&bed.kids().await["kid"]);
    let started = std::time::Instant::now();
    // Each message finds the child settled: it wakes it, and the child's
    // task over it ends before the next is sent.
    let mut listener = bed.runtime.listen();
    for round in 0..DEFAULT_AGENT_MESSAGE_WAKE_BUDGET {
        let receipt = bed
            .send(&parent, &kid.session_id, &format!("ping {round}"))
            .await;
        let (_, done) = until_done_of(&mut listener, &kid.session_id).await;
        assert_eq!(
            (receipt.delivery_status, done.outcome),
            (AgentMessageDeliveryStatus::Delivered, TaskState::Done)
        );
    }
    let refused = bed.send(&parent, &kid.session_id, "one more").await;
    let window = DEFAULT_AGENT_MESSAGE_WAKE_WINDOW_MS;
    // Whole milliseconds since the first wake: at most the window, and at
    // least what is left of it after everything since the loop began.
    let elapsed = u64::try_from(started.elapsed().as_millis()).unwrap() + 1;
    let in_window = matches!(
        refused.delivery_status,
        AgentMessageDeliveryStatus::WakeRefused { retry_after_ms }
            if retry_after_ms <= window && retry_after_ms + elapsed >= window
    );
    assert_eq!(
        (
            in_window,
            refused.delivered_at,
            refused.queued_at,
            kid.wakes.spent(&bed.parent)
        ),
        (true, None, None, DEFAULT_AGENT_MESSAGE_WAKE_BUDGET)
    );
    bed.close().await;
}

/// A message to a receiver in a turn queues behind it and spends no wake.
#[tokio::test]
async fn a_busy_receiver_queues_a_message_without_spending_a_wake() {
    let mut bed = bed(json!({
        "responses": [spawn_kid(HOLD_TASK), { "text": "WAITING" }, { "text": "PARENT DONE" }],
        "children": { "kid": [{ "text": "kid finished" }, { "text": "kid heard" }] },
    }))
    .await;
    bed.input("delegate").await;
    bed.until_done().await;
    // The child's model call waits: its turn is streaming.
    bed.hold.entered.notified().await;
    let parent = bed.node(&bed.parent);
    let kid = Arc::clone(&bed.kids().await["kid"]);
    let receipt = bed.send(&parent, &kid.session_id, "ping").await;
    assert_eq!(
        (receipt.delivery_status, kid.wakes.spent(&bed.parent)),
        (AgentMessageDeliveryStatus::Queued, 0)
    );
    bed.hold.release.add_permits(8);
    bed.close().await;
}

/// A client's follow-up (the CLI's `send --follow-up`) to a session in a
/// turn waits on its agent's follow-up queue, not its steers, spends no
/// sender's wake, and is answered as queued.
#[tokio::test]
async fn a_clients_follow_up_to_a_busy_session_queues_behind_its_turn() {
    let mut bed = bed(json!({
        "responses": [spawn_kid(HOLD_TASK), { "text": "WAITING" }, { "text": "PARENT DONE" }],
        "children": { "kid": [{ "text": "kid finished" }, { "text": "kid heard" }] },
    }))
    .await;
    bed.input("delegate").await;
    bed.until_done().await;
    bed.hold.entered.notified().await;
    let kid = Arc::clone(&bed.kids().await["kid"]);
    let receipt = bed
        .runtime
        .subagents()
        .send_message(
            &kid.session_id,
            "ping",
            MessageSender::Client("cli".to_string()),
            Delivery::FollowUp,
        )
        .await
        .unwrap();
    let engine = kid.engine().expect("the kid runs");
    let agent = engine.session.agent();
    assert_eq!(
        (
            receipt["deliveryStatus"].clone(),
            receipt["deliveryMode"].clone(),
            receipt["from"].clone(),
            agent.steering_previews().len(),
            agent.follow_up_previews().len(),
            kid.wakes.spent("cli"),
        ),
        (
            json!("queued"),
            json!("follow_up"),
            json!({ "clientId": "cli" }),
            0,
            1,
            0
        )
    );
    bed.hold.release.add_permits(8);
    bed.close().await;
}

/// A background command's end is published on the session's
/// `bash/done` topic with its row steered, and the settle's drive runs
/// that row as a follow-up turn.
#[tokio::test]
async fn a_background_commands_end_runs_a_follow_up_turn_through_its_topic() {
    let mut bed = bed(json!({
        "responses": [
            eval_cell("(cdr (assq 'running (bash \"sleep 1; echo hi\" background: #t)))"),
            { "text": "STARTED" },
            { "text": "SAW IT" },
        ],
        "children": {},
    }))
    .await;
    let input = bed.input("start it").await;
    let settled = bed
        .runtime
        .settle(&bed.parent, SettleAfter::Task(input))
        .await
        .unwrap()
        .expect("the run settled");
    let topic = format!("session/{}/bash/done", bed.parent);
    let notice = payload_on(&mut bed.listener, &topic).await;
    assert_eq!(
        (
            notice["taken"].clone(),
            notice["row"]["customType"].clone(),
            settled
                .terminal
                .primary
                .and_then(|primary| primary.stdout_text())
        ),
        (
            json!("steered"),
            json!("async_bash_completion"),
            Some("SAW IT".to_string())
        )
    );
    bed.close().await;
}

/// A wake-idle notice (`[bash-quiet]`) that reaches a session in a turn is
/// dropped: nothing is steered, and its topic says so.
#[tokio::test]
async fn a_wake_idle_notice_to_a_session_in_a_turn_is_dropped() {
    let mut bed = bed(json!({
        "responses": [spawn_kid(HOLD_TASK), { "text": "WAITING" }],
        "children": { "kid": [{ "text": "kid finished" }] },
    }))
    .await;
    bed.input("delegate").await;
    bed.until_done().await;
    bed.hold.entered.notified().await;
    let kid = Arc::clone(&bed.kids().await["kid"]);
    let row = create_async_bash_quiet_message(
        &[QuietJob {
            job: "job-1".to_string(),
            pid: 1,
            command: "sleep 600".to_string(),
            elapsed_ms: 180_000,
            quiet_ms: 180_000,
            output: String::new(),
            output_truncated: false,
        }],
        0,
    );
    let admission = kernel_notice_sink(&kid)(KernelNotice {
        row,
        preview_label: ASYNC_BASH_QUIET_PREVIEW_LABEL,
        delivery: NoticeDelivery::WakeIdle,
    });
    let topic = format!("session/{}/bash/quiet", kid.session_id);
    let notice = payload_on(&mut bed.listener, &topic).await;
    let queued = kid
        .engine()
        .is_some_and(|engine| engine.session.agent().has_queued_messages());
    assert_eq!(
        (admission, queued, notice["taken"].clone()),
        (NoticeAdmission::DroppedBusy, false, json!("dropped_busy"))
    );
    bed.hold.release.add_permits(8);
    bed.close().await;
}

/// A root's family lists the runtime's other root sessions as its siblings,
/// by the name a client's rename gave them (the old daemon's
/// `row_is_sibling` for a top-level session).
#[tokio::test]
async fn a_roots_family_lists_the_other_roots_as_siblings() {
    use pa_core::session_engine::agent_messaging::AgentObserveController;
    let bed = bed(json!({ "responses": [] })).await;
    let other = bed
        .runtime
        .create_session(SessionSpec {
            cwd: bed.cwd.clone(),
            ..SessionSpec::default()
        })
        .await
        .unwrap();
    bed.runtime
        .subagents()
        .set_session_name(&other, "the other root");
    let listed = super::FamilyObserve(bed.node(&bed.parent))
        .list_agents()
        .await
        .unwrap();
    let siblings: Vec<(String, Option<AgentFamilyRelationship>, Option<String>)> = listed
        .agents
        .into_iter()
        .map(|agent| (agent.session_id, agent.relationship, agent.session_name))
        .collect();
    assert_eq!(
        siblings,
        vec![(
            other.clone(),
            Some(AgentFamilyRelationship::Sibling),
            Some("the other root".to_string())
        )]
    );
    bed.runtime.finish(&other).await.unwrap();
    bed.close().await;
}

/// A parent opened again lists its family from the ledger without building
/// a child: the children are passive until used, and a message to one
/// builds that one alone and delivers to it, as the old daemon's passive
/// ledger children were opened only when needed.
#[tokio::test]
async fn a_reopened_family_builds_a_child_only_once_one_is_used() {
    let first = bed(json!({
        "responses": [
            eval_cell("(rlm-spawn \"go\" name: \"a\") (rlm-spawn \"go\" name: \"b\") (job-wait (job-list kind: \"child\") 60)"),
            { "text": "SPAWNED" },
            { "text": "PARENT" },
            { "text": "PARENT" },
        ],
        "children": { "a": [{ "text": "a done" }], "b": [{ "text": "b done" }] },
    }))
    .await;
    let family = |bed: &Bed| {
        // The bed's agent dir sits beside its work dir.
        let agent_dir = bed.cwd.parent().expect("a work dir").join("agent");
        bed.runtime.subagents().attach_daemon(DaemonFamily::new(
            &agent_dir,
            &bed.cwd.join("sessions"),
            Arc::new(|_: &str| {}),
        ));
    };
    // The spawns are recorded in the ledger.
    family(&first);
    let input = first.input("delegate").await;
    first
        .runtime
        .settle(&first.parent, SettleAfter::Task(input))
        .await
        .unwrap();
    let Bed {
        runtime,
        parent,
        cwd,
        _dir: dir,
        ..
    } = first;
    runtime.finish(&parent).await.unwrap();
    runtime.shutdown().await;

    // The next runtime opens the parent again, then its family.
    let again = SessionSpec {
        id: Some(parent.clone()),
        cwd,
        ..SessionSpec::default()
    };
    let second = bed_in(
        dir,
        json!({
            "responses": [{ "text": "PARENT" }, { "text": "PARENT" }],
            "children": { "a": [{ "text": "a heard" }], "b": [] },
        }),
        again,
    )
    .await;
    family(&second);
    let reopened = second
        .runtime
        .subagents()
        .reopen_children(&parent)
        .await
        .unwrap();
    let opened_builds = second.builds.lock().unwrap().clone();
    let kids = second.kids().await;
    let mut listener = second.runtime.listen();
    let receipt = second
        .send(&second.node(&parent), &kids["a"].session_id, "ping")
        .await;
    let (_, done) = until_done_of(&mut listener, &kids["a"].session_id).await;
    assert_eq!(
        (
            reopened,
            kids.keys().cloned().collect::<Vec<_>>(),
            opened_builds,
            receipt.delivery_status,
            done.outcome,
            second.builds.lock().unwrap().clone(),
        ),
        (
            2,
            vec!["a".to_string(), "b".to_string()],
            vec!["parent".to_string()],
            AgentMessageDeliveryStatus::Delivered,
            TaskState::Done,
            vec!["parent".to_string(), "a".to_string()],
        )
    );
    second.close().await;
}

/// `rlm-spawn` given a task list starts one child per task and returns one
/// table in task order once they settle: each child's answer, a refused
/// spawn reported on its own row, and no settle notice for any of them.
#[tokio::test]
async fn a_task_list_spawns_its_children_and_returns_their_table_in_order() {
    let mut bed = bed(json!({
        "responses": [
            eval_cell(
                "(map (lambda (row) (list (cdr (assq 'name row)) (cdr (assq 'status row)) (cdr (assq 'answer row)))) \
                   (rlm-spawn (list '((name . \"first\") (prompt . \"one\")) \
                                    '((name . \"second\") (prompt . \"two\")) \
                                    '((name . \"first\") (prompt . \"again\")))))",
            ),
            { "text": "TABLED" },
        ],
        "children": {
            "first": [{ "text": "first answered" }],
            "second": [{ "text": "second answered" }],
        },
    }))
    .await;
    bed.input("fan out").await;
    let (stream, done) = bed.until_done().await;
    let tables: Vec<Value> = stream
        .iter()
        .filter(|payload| payload["type"] == "tool_execution_end")
        .map(|payload| payload["result"]["details"]["result"].clone())
        .collect();
    let notices = bed
        .close()
        .await
        .into_iter()
        .filter(|entry| {
            entry["customType"] == "rlm_child_terminal_notice"
                || entry["customType"] == "rlm_child_failure"
        })
        .count();
    assert_eq!(
        (done.outcome, tables, notices),
        (
            TaskState::Done,
            vec![json!(
                "((\"first\" \"done\" \"first answered\") (\"second\" \"done\" \"second answered\") (\"first\" \"refused\" #f))"
            )],
            0
        )
    );
}

/// `rlm-spawn` given a task list and `worktree: #t` starts each child in a
/// worktree of its own named after its task: each child's write lands in
/// its own checkout, each row names its worktree, and a task whose
/// worktree cannot be made (its name is taken) is refused on its row.
#[tokio::test]
async fn a_task_list_with_worktree_starts_each_child_in_its_own_checkout() {
    let dir = tempfile::TempDir::new().unwrap();
    let agent_dir = dir.path().join("agent");
    std::fs::create_dir_all(&agent_dir).unwrap();
    std::fs::write(
        agent_dir.join("settings.json"),
        json!({ "compaction": { "enabled": false } }).to_string(),
    )
    .unwrap();
    let cwd = dir.path().join("work");
    std::fs::create_dir_all(&cwd).unwrap();
    std::fs::write(cwd.join("README"), "project\n").unwrap();
    // A throwaway repository of the test's own, with an identity of its own.
    for args in [
        &["init", "-q"][..],
        &["add", "README"][..],
        &[
            "-c",
            "user.name=Task List Test",
            "-c",
            "user.email=task-list@test.invalid",
            "commit",
            "-q",
            "-m",
            "init",
        ][..],
    ] {
        let status = pa_types::session_scope::std_command("git")
            .args(args)
            .current_dir(&cwd)
            .status()
            .unwrap();
        assert!(status.success(), "git {args:?}");
    }
    let child = |name: &str| {
        json!([
            eval_cell(&format!("(fs-write \"marker\" \"made by {name}\")")),
            { "text": format!("{name} answered") },
        ])
    };
    let mut bed = bed_in(
        dir,
        json!({
            "responses": [
                eval_cell(
                    r#"(define table
  (rlm-spawn (list '((name . "first") (prompt . "one"))
                   '((name . "second") (prompt . "two"))
                   '((name . "first") (prompt . "again")))
             worktree: #t))
(define (checkout row) (cdr (assq 'worktree row)))
(list (map (lambda (row)
             (list (cdr (assq 'name row))
                   (cdr (assq 'status row))
                   (and (checkout row) (cdr (assq 'name (checkout row))))))
           table)
      (map (lambda (row)
             (and (checkout row)
                  (cdr (assq 'output
                             (bash (string-append "cat " (cdr (assq 'path (checkout row))) "/marker"))))))
           table)
      (map (lambda (wt) (cdr (assq 'name wt))) (job-list kind: "worktree")))"#,
                ),
                { "text": "TABLED" },
            ],
            "children": { "first": child("first"), "second": child("second") },
        }),
        SessionSpec {
            cwd,
            ..SessionSpec::default()
        },
    )
    .await;
    bed.input("fan out").await;
    let (stream, done) = bed.until_done().await;
    let tables: Vec<Value> = stream
        .iter()
        .filter(|payload| payload["type"] == "tool_execution_end")
        .map(|payload| payload["result"]["details"]["result"].clone())
        .collect();
    bed.close().await;
    assert_eq!(
        (done.outcome, tables),
        (
            TaskState::Done,
            vec![json!(
                "(((\"first\" \"done\" \"first\") (\"second\" \"done\" \"second\") (\"first\" \"refused\" #f)) (\"made by first\" \"made by second\" #f) (\"first\" \"second\"))"
            )],
        )
    );
}

mod run_slots;
#[cfg(test)]
mod workers;
