//! Subagents: the `rlm.*` children of the runtime's sessions, each a runtime
//! session of its own.
//!
//! Every open session has a [`Node`] in the runtime's [`Subagents`]: its
//! place in the family tree, its children, and the facts the quiescence drive
//! waits on. A spawn ([`host`]) opens the child as a runtime session built by
//! the same [`crate::SessionBuilder`] (its [`crate::SubagentSpec`] says what
//! it inherits), delivers the parent's task to it as today's `agent_message`
//! row, and publishes an empty [`AgentInput`] on `agent/<child>/input`: an
//! empty input runs the rows delivered to the session to quiescence. The
//! parent hears the child through a subscription on `agent/<child>/done`,
//! whose delivery ([`Subagents::deliver_done`]) settles the child and steers
//! the terminal or failure notice onto the parent, as the inline host did.
//! The family's `agent_message.*` ([`messages`]) publishes each message on
//! the receiver's `agent/<to>/inbox`, which the runtime's inbox subscription
//! delivers under the daemon's wake budget ([`inbox`]); the kernel's notices
//! go through the bus the same way ([`notices`]).
//!
//! A session is at rest ([`has_unsettled_rlm_work`]) when no child is
//! unsettled, no late receipt is pending, no row waits on its agent, and no
//! background command runs; [`drive_to_quiescence`] runs the rows that leave
//! until it is. A subagent's task ends there, so its `done` follows its whole
//! subtree.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock, Weak};

use pa_core::session_engine::agent_controls::AgentMessagePause;
use pa_core::session_engine::agent_messaging::AgentMessageWaits;
use pa_core::session_engine::engine::SessionEngine;
use pa_core::session_engine::goal_boundary::custom_message_to_loop_row;
use pa_core::session_engine::rlm_depth::{DelegationDepth, DepthBound};
use pa_core::session_engine::rlm_notices::{
    cap_text, compact_rlm_text, create_rlm_child_failure_message, create_rlm_child_terminal_notice,
    RlmChildTerminalNotice, ANSWER_TEXT_MAX_CHARS,
};
use pa_core::session_engine::semantic_edges::{
    last_committed_request_id, semantic_edge_ledger_path,
};
use pa_types::ai::{Model, ModelThinkingLevel};
use pa_types::event_log::{
    AgentDone, AgentInput, AgentTarget, Event, NewEvent, Priority, Route, Scope, Subscription,
    TaskFailure, TaskState, Topic, TopicFilter, Trust,
};
use pa_types::session::CustomMessage;
use serde_json::{json, Value};
use tokio::sync::{watch, Notify};

use crate::lock;
use crate::session::{Outbox, SessionInteraction, SessionSpec, SessionStream};
use crate::subscriptions::{MemorySessionTree, Registry};
use crate::trust::TaskTrust;
use crate::turn::boundary::TurnBoundary;

mod controls;
mod family;
mod host;
mod inbox;
mod messages;
mod notices;
mod slots;
#[cfg(test)]
mod tests;
mod workers;

pub(crate) use controls::{ChildStop, ChildStopped};
pub(crate) use family::{DaemonFamily, RootSessionRequest, RootSessions};
pub(crate) use host::SessionSubagents;
pub(crate) use messages::{
    late_sent_agent_message_sink, FamilyMessages, FamilyObserve, MessageSender,
};
pub(crate) use notices::kernel_notice_sink;
pub(crate) use slots::{RunSlot, RunSlots};
pub(crate) use workers::{WorkerAdmission, WorkerJob};

/// What names a child's `agent/<child>/done` subscription: this, then the
/// child's session id.
pub(crate) const SUBSCRIPTION_PREFIX: &str = "subagent/";

/// The id of the subscription that delivers every session's agent messages
/// (`agent/+/inbox`, [`Subagents::deliver_inbox`]).
pub(crate) const INBOX_SUBSCRIPTION: &str = "runtime/inbox";

/// The id of the subscription that wakes every session for the kernel
/// notices it steered (`session/+/bash/+`, [`Subagents::deliver_notice`]).
pub(crate) const NOTICE_SUBSCRIPTION: &str = "runtime/bash";

/// The runtime's sessions as the subagents reach them: opening a child,
/// ending its tasks and closing it.
///
/// The runtime implements it over its sessions and task queue. `open` opens
/// a session on its own thread and returns at once (its engine builds
/// there); `cancel` cancels the session's queued tasks and aborts its
/// running one without waiting for it; `close` waits until the session's
/// thread has finished the task it runs and ended. None of them waits on the
/// bus, so a route may call them.
pub(crate) trait SessionControl: Send + Sync {
    /// Opens a session; its id.
    fn open(&self, spec: SessionSpec) -> anyhow::Result<String>;

    /// Ends `session`'s tasks.
    fn cancel(&self, session: &str) -> pa_agent::BoxFut<'_, anyhow::Result<()>>;

    /// Closes `session`.
    fn close(&self, session: &str) -> pa_agent::BoxFut<'_, ()>;

    /// Arms the scheduled jobs of the subagent `spec` opens as `id` while it
    /// is passive (opened again with no engine yet), so a job of its that
    /// comes due builds it; blocking (it reads the job store).
    fn arm_passive(&self, id: &str, spec: &SessionSpec);
}

/// The family tree of the runtime's sessions.
pub(crate) struct Subagents {
    nodes: Mutex<HashMap<String, Arc<Node>>>,
    outbox: Outbox,
    tree: MemorySessionTree,
    attached: OnceLock<Attached>,
    /// The senders waiting to hear how their agent messages went.
    answers: inbox::InboxAnswers,
    /// The runtime daemon's family features: its spawn ledger, and with it
    /// `agent_message.wait` and `agent_observe.*`; unset in a headless run.
    daemon: OnceLock<DaemonFamily>,
    /// The worker subscriptions' lanes.
    workers: workers::WorkerLanes,
    /// The `subagentMaxConcurrent` cap's slots, shared by every subagent of
    /// the runtime.
    pub(crate) slots: RunSlots,
}

/// What the runtime gives the subagents once its bus is up.
struct Attached {
    registry: Arc<Mutex<Registry>>,
    control: Weak<dyn SessionControl>,
}

impl Subagents {
    /// The tree of a runtime publishing through `outbox`, recording each
    /// child under its parent in `tree`.
    pub(crate) fn new(outbox: Outbox, tree: MemorySessionTree) -> Self {
        Subagents {
            nodes: Mutex::new(HashMap::new()),
            outbox,
            tree,
            attached: OnceLock::new(),
            answers: Mutex::new(HashMap::new()),
            daemon: OnceLock::new(),
            workers: workers::WorkerLanes::default(),
            slots: RunSlots::default(),
        }
    }

    /// Gives the tree the runtime daemon's family features: every spawn,
    /// rename, settle and delete from now on is recorded in `family`, and
    /// the sessions built from now on serve `agent_message.wait` and
    /// `agent_observe.*`. Attached once; a second attach changes nothing.
    pub(crate) fn attach_daemon(&self, family: DaemonFamily) {
        let _ = self.daemon.set(family);
    }

    /// The runtime daemon's family features, when this runtime is one.
    pub(crate) fn daemon(&self) -> Option<&DaemonFamily> {
        self.daemon.get()
    }

    /// The session that open session `id`'s newest named wait waits on (its
    /// roster summary's `waitingOn`).
    pub(crate) fn waiting_on(&self, id: &str) -> Option<String> {
        self.node(id).and_then(|node| node.waits.waiting_on())
    }

    /// Every open session's wait edge, as the wait-cycle walk reads a
    /// roster: its id, name, and the session its newest named wait waits on.
    fn wait_roster(&self) -> Vec<Value> {
        let nodes: Vec<Arc<Node>> = lock(&self.nodes).values().cloned().collect();
        nodes
            .iter()
            .map(|node| {
                json!({
                    "activeSessionId": node.session_id,
                    "sessionId": node.session_id,
                    "sessionName": node.session_name(),
                    "waitingOn": node.waits.waiting_on(),
                })
            })
            .collect()
    }

    /// Gives the tree the bus's subscriptions and the runtime's sessions,
    /// and subscribes every session's inbox and kernel notices.
    pub(crate) fn attach(&self, registry: Arc<Mutex<Registry>>, control: Weak<dyn SessionControl>) {
        for (id, filter) in [
            (INBOX_SUBSCRIPTION, "agent/+/inbox"),
            (NOTICE_SUBSCRIPTION, "session/+/bash/+"),
        ] {
            let added = TopicFilter::new(filter)
                .map_err(anyhow::Error::from)
                .and_then(|filter| {
                    lock(&registry)
                        .add(Subscription {
                            id: id.to_string(),
                            scope: Scope::Global,
                            filter,
                            when: None,
                            throttle_ms: 0,
                            debounce_ms: 0,
                            route: Route::Agent {
                                target: AgentTarget::Origin,
                                prompt: String::new(),
                                priority: Priority::Steer,
                            },
                            trust: Trust::Owner,
                        })
                        .map_err(anyhow::Error::from)
                });
            if let Err(error) = added {
                tracing::error!("subscription {id} is not on the bus: {error:#}");
            }
        }
        // Attached once, by the runtime's open.
        let _ = self.attached.set(Attached { registry, control });
    }

    /// The node of the open session `id`.
    fn node(&self, id: &str) -> Option<Arc<Node>> {
        lock(&self.nodes).get(id).cloned()
    }

    /// Records `name` as open session `id`'s name (a client's rename): what
    /// its family's `agent_observe.*` and its delivered rows name it by.
    pub(crate) fn set_session_name(&self, id: &str, name: &str) {
        if let Some(node) = self.node(id) {
            *lock(&node.session_name) = Some(name.to_string());
        }
    }

    /// The stream of the open session `id`.
    pub(crate) fn stream(&self, id: &str) -> Option<Arc<SessionStream>> {
        self.node(id).map(|node| Arc::clone(&node.stream))
    }

    /// The interaction surface of the open session `id`.
    pub(crate) fn interaction(&self, id: &str) -> Option<Arc<SessionInteraction>> {
        self.node(id).map(|node| Arc::clone(&node.interaction))
    }

    /// The transcript of every session the runtime runs, a subagent's
    /// included, with its family's root: the roots the passive walk starts
    /// from as residents (pa-core's `RosterWalkRoot`).
    pub(crate) fn resident_transcripts(&self) -> Vec<(PathBuf, String)> {
        lock(&self.nodes)
            .values()
            .filter(|node| !node.is_disposed())
            .filter_map(|node| {
                let file = lock(&node.adopted).session_file.clone()?;
                Some((PathBuf::from(file), node.root_id()))
            })
            .collect()
    }

    /// Every open session's interaction surface.
    pub(crate) fn interactions(&self) -> Vec<Arc<SessionInteraction>> {
        lock(&self.nodes)
            .values()
            .map(|node| Arc::clone(&node.interaction))
            .collect()
    }

    /// Waits until every subagent below open session `id` has settled and
    /// no late receipt of its is pending: the subtree's settle. The session's
    /// own lane and agent are its caller's to wait on. Answers at once for a
    /// session not open.
    pub(crate) async fn subtree_settled(&self, id: &str) {
        let Some(node) = self.node(id) else {
            return;
        };
        loop {
            // The wake registers before the checks: a settle that lands
            // mid-scan still wakes the wait.
            let notified = node.activity.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            let mut unsettled = node.pending_receipts.load(Ordering::SeqCst) > 0;
            if !unsettled {
                for child in node.children.lock().await.iter() {
                    if child_is_unsettled(child).await {
                        unsettled = true;
                        break;
                    }
                }
            }
            if !unsettled || node.is_disposed() {
                return;
            }
            notified.await;
        }
    }

    /// Whether a row delivered to open session `id` waits on its agent: no
    /// task has taken it yet. False for a session not open or not built.
    pub(crate) fn rows_waiting(&self, id: &str) -> bool {
        self.node(id)
            .and_then(|node| node.engine())
            .is_some_and(|engine| engine.session.agent().has_queued_messages())
    }

    /// Delivers `row` to open session `id` ([`deliver_row`]) once its
    /// engine is built.
    ///
    /// # Errors
    ///
    /// The session is not open, its engine could not be built, or the row
    /// has no loop form.
    pub(crate) async fn deliver_row_to(&self, id: &str, row: &CustomMessage) -> anyhow::Result<()> {
        let node = self.built_node(id).await?;
        deliver_row(&node, serde_json::to_value(row)?, Delivery::Steer)
    }

    /// Lets go of closed root session `id`'s node when no subagent sits below
    /// it, so the session opened again waits for its new engine's build
    /// ([`Subagents::built_node`]) instead of reading the old one's.
    pub(crate) async fn forget_root(&self, id: &str) {
        let Some(node) = self.node(id) else {
            return;
        };
        if node.parent.is_none() && node.children.lock().await.is_empty() {
            let mut nodes = lock(&self.nodes);
            if nodes.get(id).is_some_and(|held| Arc::ptr_eq(held, &node)) {
                nodes.remove(id);
            }
        }
    }

    /// The node of open session `id` once its engine is built (a passive
    /// child's build started first).
    ///
    /// # Errors
    ///
    /// The session is not open, or its engine could not be built.
    pub(crate) async fn built_node(&self, id: &str) -> anyhow::Result<Arc<Node>> {
        let node = self
            .node(id)
            .ok_or_else(|| anyhow::anyhow!("session {id} is not open"))?;
        // A passive child is built on its first use.
        self.open_passive(id);
        let mut built = node.built.subscribe();
        match built.wait_for(Option::is_some).await {
            Ok(outcome) => {
                if let Some(Err(error)) = outcome.as_ref() {
                    anyhow::bail!("session {id}'s engine was not built: {error}");
                }
            }
            Err(_) => anyhow::bail!("session {id} ended before its engine was built"),
        }
        Ok(node)
    }

    /// Opens subagent `id` in the runtime when its family opened it again
    /// passive ([`Subagents::reopen_children`]): its session starts on its
    /// own host thread, which builds its engine (a failed open is its build's
    /// outcome). Returns at once; whether this call started the open. A
    /// disposed child is not opened.
    pub(crate) fn open_passive(&self, id: &str) -> bool {
        let Some(node) = self.node(id) else {
            return false;
        };
        // Under the delivery gate its disposal takes: a child is either
        // disposed before this reads it, or opened before its disposal
        // closes its session.
        let _delivery_guard = lock(&node.delivery_gate);
        if node.is_disposed() {
            return false;
        }
        let Some(spec) = lock(&node.passive).take() else {
            return false;
        };
        if let Err(error) = self.control().and_then(|control| control.open(spec)) {
            node.built(Err(format!("{error:#}")));
        }
        true
    }

    /// The node of the session `spec` opens as `id`: the one a spawn made for
    /// it, or a new root (in the runtime daemon, whose recorded children
    /// [`Subagents::reopen_children`] opens again).
    pub(crate) fn node_for(self: &Arc<Self>, id: &str, spec: &SessionSpec) -> Arc<Node> {
        let mut nodes = lock(&self.nodes);
        if let Some(node) = nodes.get(id) {
            return Arc::clone(node);
        }
        let node = Arc::new(Node::new(
            self,
            id.to_string(),
            spec,
            /*depth*/ 0,
            DepthBound::resolved(0, "default"),
            /*parent*/ None,
        ));
        nodes.insert(id.to_string(), Arc::clone(&node));
        drop(nodes);
        // The runtime daemon opens again the family the ledger keeps under
        // the session, off the open, once its engine is built.
        if self.daemon().is_some() {
            if let Ok(handle) = tokio::runtime::Handle::try_current() {
                let (tree, id) = (Arc::clone(self), id.to_string());
                handle.spawn(async move {
                    match tree.reopen_children(&id).await {
                        Ok(0) => {}
                        Ok(reopened) => {
                            tracing::info!("session {id}'s {reopened} subagents were opened again");
                        }
                        Err(error) => {
                            tracing::warn!(
                                "session {id}'s subagents were not opened again: {error:#}"
                            );
                        }
                    }
                });
            }
        }
        node
    }

    /// The runtime's sessions, while it runs.
    fn control(&self) -> anyhow::Result<Arc<dyn SessionControl>> {
        self.attached
            .get()
            .and_then(|attached| attached.control.upgrade())
            .ok_or_else(|| anyhow::anyhow!("the runtime is not running"))
    }

    /// Settles the child session `child` on its `done` (the subscription
    /// [`SUBSCRIPTION_PREFIX`]`<child>` routes it here): its answer and
    /// verdict, and the notice to its parent.
    pub(crate) async fn deliver_done(&self, child: &str, event: &Event) {
        let Some(node) = self.node(child) else {
            return;
        };
        let Some(parent) = node.parent_node() else {
            return;
        };
        let Some(child) = parent
            .children
            .lock()
            .await
            .iter()
            .find(|child| Arc::ptr_eq(&child.node, &node))
            .cloned()
        else {
            return;
        };
        let done = match serde_json::from_value::<AgentDone>(event.event.payload.clone()) {
            Ok(done) => done,
            Err(error) => {
                tracing::error!(
                    "subagent {}'s done is malformed: {error}",
                    child.rlm_child_id
                );
                return;
            }
        };
        // A failed reply is read from the transcript, as the turn left it.
        let cut = match (done.outcome, done.failure) {
            (TaskState::Done, _) | (TaskState::Failed, Some(TaskFailure::Reply)) => None,
            (TaskState::Failed, Some(TaskFailure::Turn | TaskFailure::Command) | None) => {
                Some(RunCut::failed(done.error.unwrap_or_default()))
            }
            (TaskState::Cancelled, _) => Some(RunCut {
                status: "cancelled",
                error: "The subagent's task was cancelled".to_string(),
            }),
            (TaskState::Queued | TaskState::Running, _) => return,
        };
        settle_child(&child, cut, event.event.trust).await;
    }
}

/// One subagent below a session, as the state queries show it: its
/// handle, name, depth below the session, roster status, session and its
/// own subagents.
pub(crate) struct FamilyMember {
    pub(crate) child_id: String,
    pub(crate) name: String,
    pub(crate) depth: u32,
    pub(crate) status: &'static str,
    pub(crate) session_id: String,
    /// Opened again as a settled child and not run since (see
    /// [`Subagents::wake_reopened`]).
    pub(crate) dormant: bool,
    pub(crate) children: Vec<FamilyMember>,
}

/// Where a subagent stands in its family, as the old roster's summary
/// names it: its handle, its depth below its root, its transcript, and its
/// parent's id and transcript.
pub(crate) struct Lineage {
    pub(crate) child_id: String,
    pub(crate) depth: u32,
    pub(crate) session_file: Option<String>,
    pub(crate) parent_id: String,
    pub(crate) parent_file: Option<String>,
}

impl Subagents {
    /// Where open session `id` stands in its family; `None` for a root, a
    /// session the runtime does not run, or one whose parent is gone.
    pub(crate) fn lineage(&self, id: &str) -> Option<Lineage> {
        let node = self.node(id)?;
        let parent = node.parent_node()?;
        let session_file = lock(&node.adopted).session_file.clone();
        let parent_file = lock(&parent.adopted).session_file.clone();
        Some(Lineage {
            child_id: node.rlm_child_id.clone()?,
            depth: node.depth,
            session_file,
            parent_id: parent.session_id.clone(),
            parent_file,
        })
    }

    /// The subagents below open session `id`, each with its own, in spawn
    /// order; none for a session the runtime does not run.
    pub(crate) async fn family_of(&self, id: &str) -> Vec<FamilyMember> {
        let Some(root) = self.node(id) else {
            return Vec::new();
        };
        // Depth first, without recursion: walked in reverse, every member
        // comes after its subtree and its siblings keep their spawn order.
        let mut levels: Vec<(Arc<Node>, u32)> = vec![(root, 0)];
        let mut members: HashMap<String, Vec<FamilyMember>> = HashMap::new();
        let mut order = Vec::new();
        while let Some((node, depth)) = levels.pop() {
            order.push((Arc::clone(&node), depth));
            for child in node.children.lock().await.iter() {
                levels.push((Arc::clone(&child.node), depth + 1));
            }
        }
        for (node, depth) in order.into_iter().rev() {
            let Some(parent) = node.parent_node() else {
                continue;
            };
            let child = parent
                .children
                .lock()
                .await
                .iter()
                .find(|child| Arc::ptr_eq(&child.node, &node))
                .cloned();
            let Some(child) = child else {
                continue;
            };
            let unsettled = child_is_unsettled(&child).await;
            if unsettled {
                child.reopened.store(false, Ordering::SeqCst);
            }
            let status = if unsettled {
                "running"
            } else {
                match child.state.lock().await.status {
                    "done" => "completed",
                    other => other,
                }
            };
            let member = FamilyMember {
                child_id: child.rlm_child_id.clone(),
                name: node
                    .session_name()
                    .unwrap_or_else(|| child.rlm_child_id.clone()),
                depth,
                status,
                session_id: node.session_id.clone(),
                dormant: child.reopened.load(Ordering::SeqCst),
                children: members.remove(&node.session_id).unwrap_or_default(),
            };
            members
                .entry(parent.session_id.clone())
                .or_default()
                .push(member);
        }
        members.remove(id).unwrap_or_default()
    }

    /// Whether session `id` is a child opened again as settled and not run
    /// or opened by a client since.
    pub(crate) async fn is_dormant(&self, id: &str) -> bool {
        match self.child_of(id).await {
            Some(child) => child.reopened.load(Ordering::SeqCst),
            None => false,
        }
    }

    /// A client opens the transcript of subagent `id`: a child opened again
    /// from the ledger and not run since is the old daemon's passive ledger
    /// child, which a client opens as its own session, so the runtime lets
    /// it go from its parent's family (it holds no work); the family opened
    /// again later finds it in the ledger. Whether it was let go.
    pub(crate) async fn release_dormant(&self, id: &str) -> bool {
        let Some(child) = self.child_of(id).await else {
            return false;
        };
        let Some(parent) = child.node.parent_node() else {
            return false;
        };
        {
            let mut children = parent.children.lock().await;
            if !child.reopened.load(Ordering::SeqCst) || child_is_unsettled(&child).await {
                return false;
            }
            children.retain(|other| !Arc::ptr_eq(other, &child));
        }
        dispose_child(&child).await;
        true
    }

    /// Subagent `id`'s record under its parent.
    async fn child_of(&self, id: &str) -> Option<Arc<Child>> {
        let node = self.node(id)?;
        let parent = node.parent_node()?;
        let children = parent.children.lock().await;
        children
            .iter()
            .find(|child| Arc::ptr_eq(&child.node, &node))
            .cloned()
    }

    /// The roster of open session `id`'s direct subagents, in spawn order,
    /// each row in the old daemon's `get_rlm_children` shape (`id`,
    /// `activeSessionId`, `sessionName`, `label`, `status`, `durationMs`,
    /// `sessionDir`, and `model`, `answerPreview` and `error` when known);
    /// `status` is `running` while the child has live work, else its verdict
    /// (`done`, `error`, `cancelled`). None for a session the runtime does
    /// not run.
    pub(crate) async fn roster(&self, id: &str) -> Vec<Value> {
        let Some(node) = self.node(id) else {
            return Vec::new();
        };
        let children = node.children.lock().await.clone();
        let mut rows = Vec::with_capacity(children.len());
        for child in &children {
            rows.push(child.row().await);
        }
        rows
    }

    /// Cancels the run of open session `id`'s direct subagent `child` (its
    /// handle, session id or name): its queued tasks end and its running turn
    /// is aborted, and its `done` settles it as cancelled. Whether it had live
    /// work to cancel; an unknown or settled child answers `false`.
    ///
    /// # Errors
    ///
    /// The runtime is not running, or a cancelled task was not saved.
    pub(crate) async fn cancel_child(&self, id: &str, child: &str) -> anyhow::Result<bool> {
        let Some(node) = self.node(id) else {
            return Ok(false);
        };
        let Ok(child) = node.find_child(child).await else {
            return Ok(false);
        };
        if !child_is_unsettled(&child).await {
            return Ok(false);
        }
        self.control()?.cancel(&child.node.session_id).await?;
        Ok(true)
    }
}

/// One session's place in the family tree.
pub(crate) struct Node {
    /// The tree it is a node of.
    pub(crate) tree: Weak<Subagents>,
    /// The session's id.
    pub(crate) session_id: String,
    /// Its handle under its parent, when it is a spawned child.
    rlm_child_id: Option<String>,
    /// Where it runs (a replaced session moves it), and its environment: a
    /// child inherits both.
    cwd: Mutex<PathBuf>,
    env: BTreeMap<String, String>,
    /// What its built engine says about it.
    adopted: Mutex<Adopted>,
    /// The recorded session name (children: the spawn name).
    session_name: Mutex<Option<String>>,
    /// Serializes same-parent spawn admissions (the name check through the
    /// children push); host requests run as detached tasks.
    spawn_gate: tokio::sync::Mutex<()>,
    /// Serializes message admission with disposal; never held across an
    /// await.
    delivery_gate: Mutex<()>,
    depth: u32,
    /// The delegation depth bound: the root's resolves when its engine is
    /// built and adapts when no setting fixes it; a child inherits its
    /// parent's bound fixed at spawn.
    delegation: Arc<DelegationDepth>,
    parent: Option<Weak<Node>>,
    children: tokio::sync::Mutex<Vec<Arc<Child>>>,
    /// Receipt callbacks must finish before the session can be at rest.
    pending_receipts: AtomicUsize,
    late_receipt_error: Mutex<Option<String>>,
    /// Fired on every event the quiescence drive waits for: a delivered
    /// row, a child's settle, a receipt, a background command's end, a
    /// disposal.
    pub(crate) activity: Notify,
    /// Set by `rlm.delete_subagent` and the run's finish: the drives
    /// observe it and stop.
    disposed: AtomicBool,
    /// The trust of the task the session runs (what the tasks it gives its
    /// children carry) and its trigger (what the messages it sends are
    /// caused by).
    pub(crate) trust: TaskTrust,
    /// The session's stream: what it tells its clients, in one order.
    pub(crate) stream: Arc<SessionStream>,
    /// The session's todo list, kernel questions and notifications, and
    /// the clients attached to answer them.
    pub(crate) interaction: Arc<SessionInteraction>,
    /// The wakes each sender has spent on this session.
    wakes: inbox::WakeBudget,
    /// The agents view's pause of the messages delivered to it.
    pub(crate) agent_messages: AgentMessagePause,
    /// Where its delegation bound comes from (`get_rlm_max_depth_status`'s
    /// `source`): a root's resolves with its bound, a child's is inherited,
    /// and a chat override's is `chat`.
    depth_source: Mutex<&'static str>,
    /// The handles of the children deleted under it: a delete of one again
    /// answers deleted, as the old daemon's did.
    deleted_children: Mutex<HashSet<String>>,
    /// The outcome of the session's first engine build; `None` until then.
    built: watch::Sender<Option<Result<(), String>>>,
    /// The session's `agent_message.wait`s: the receiving side every
    /// message delivered to it reports to.
    waits: Arc<AgentMessageWaits>,
    /// A child opened again from the ledger and not yet opened in the
    /// runtime: the spec its session opens with on first use
    /// ([`Subagents::open_passive`]). It has no engine until then.
    passive: Mutex<Option<SessionSpec>>,
    /// A subagent's hold on the runtime's run slots ([`slots`]).
    pub(crate) run_slot: Arc<RunSlot>,
}

/// What a node learns from its session's built engine.
struct Adopted {
    engine: Weak<SessionEngine>,
    session_file: Option<String>,
    session_dir: String,
    /// The model selector (`provider/id`) and thinking level the session
    /// runs, which children inherit.
    model_selector: Option<String>,
    thinking: Option<ModelThinkingLevel>,
    /// The agent dir the engine was built over (where its worktrees live).
    agent_dir: Option<PathBuf>,
}

impl Node {
    /// Where the session runs.
    pub(crate) fn cwd(&self) -> PathBuf {
        lock(&self.cwd).clone()
    }

    /// The session goes on in `cwd` (a replacement's).
    pub(crate) fn set_cwd(&self, cwd: &std::path::Path) {
        *lock(&self.cwd) = cwd.to_path_buf();
    }

    fn new(
        tree: &Arc<Subagents>,
        session_id: String,
        spec: &SessionSpec,
        depth: u32,
        bound: DepthBound,
        parent: Option<Weak<Node>>,
    ) -> Self {
        let trust = TaskTrust::default();
        // A child's bound is its parent's, fixed at spawn; a root's resolves
        // as its engine is built.
        let depth_source = if parent.is_some() {
            "inherited"
        } else {
            "default"
        };
        let stream = Arc::new(SessionStream::new(
            tree.outbox.clone(),
            &session_id,
            trust.clone(),
        ));
        Node {
            interaction: Arc::new(SessionInteraction::new(Arc::clone(&stream))),
            stream,
            tree: Arc::downgrade(tree),
            session_id,
            rlm_child_id: spec
                .subagent
                .as_ref()
                .map(|subagent| subagent.child_id.clone()),
            cwd: Mutex::new(spec.cwd.clone()),
            env: spec.env.clone(),
            adopted: Mutex::new(Adopted {
                engine: Weak::new(),
                session_file: None,
                session_dir: String::new(),
                model_selector: None,
                thinking: None,
                agent_dir: None,
            }),
            session_name: Mutex::new(spec.name.clone()),
            spawn_gate: tokio::sync::Mutex::new(()),
            delivery_gate: Mutex::new(()),
            depth,
            delegation: Arc::new(DelegationDepth::new(depth, bound)),
            parent,
            children: tokio::sync::Mutex::new(Vec::new()),
            pending_receipts: AtomicUsize::new(0),
            late_receipt_error: Mutex::new(None),
            activity: Notify::new(),
            disposed: AtomicBool::new(false),
            trust,
            wakes: inbox::WakeBudget::default(),
            agent_messages: AgentMessagePause::default(),
            depth_source: Mutex::new(depth_source),
            deleted_children: Mutex::new(HashSet::new()),
            built: watch::Sender::new(None),
            waits: Arc::new(AgentMessageWaits::default()),
            passive: Mutex::new(None),
            run_slot: Arc::default(),
        }
    }

    /// Takes in the session's built engine: its identity, the model and
    /// thinking level it runs, and (for a root) its delegation bound.
    pub(crate) async fn adopt(&self, engine: &Arc<SessionEngine>, model: &Model, agent_dir: &Path) {
        let (session_file, session_dir) = {
            let persistence = engine.session.shared_persistence();
            let manager = persistence.lock().await;
            (
                manager
                    .get_session_file()
                    .map(|path| path.display().to_string()),
                manager.get_session_dir().display().to_string(),
            )
        };
        let level = engine.session.agent().state().await.thinking_level;
        // The root's bound: chat override > global setting > env > default
        // (a root inherits nothing).
        if self.parent.is_none() {
            let (max_depth, source) = pa_core::session_engine::rlm_host::resolve_rlm_max_depth(
                session_file.as_deref(),
                /*inherited*/ None,
                &self.cwd(),
                agent_dir,
            );
            self.delegation
                .configure(0, DepthBound::resolved(max_depth, source));
            *lock(&self.depth_source) = source;
        }
        // A message waiting in the backlog counts while its row still waits
        // on the agent, not once a turn has taken it into the context.
        let queued_on = Arc::downgrade(engine);
        // A child that starts or stops waiting wakes its parent's collect,
        // and its `waitingOn` changes on the daemon's roster.
        let (parent, tree, id) = (
            self.parent.clone(),
            self.tree.clone(),
            self.session_id.clone(),
        );
        self.waits.set_hooks(
            Arc::new(move || {
                if let Some(parent) = parent.as_ref().and_then(Weak::upgrade) {
                    parent.activity.notify_waiters();
                }
                if let Some(family) = tree.upgrade().as_deref().and_then(Subagents::daemon) {
                    family.wait_edge_changed(&id);
                }
            }),
            Arc::new(move |message_id| {
                queued_on.upgrade().is_some_and(|engine| {
                    engine.session.agent().any_queued_message(|message| {
                        matches!(message, pa_agent::types::AgentMessage::Custom(custom)
                            if custom.payload.pointer("/details/id").and_then(Value::as_str)
                                == Some(message_id))
                    })
                })
            }),
        );
        *lock(&self.adopted) = Adopted {
            engine: Arc::downgrade(engine),
            session_file,
            session_dir,
            model_selector: Some(format!("{}/{}", model.provider, model.id)),
            thinking: Some(pa_core::session_engine::provider_adapter::model_thinking_level(level)),
            agent_dir: Some(agent_dir.to_path_buf()),
        };
    }

    /// Records how the session's first engine build went.
    pub(crate) fn built(&self, outcome: Result<(), String>) {
        self.built.send_if_modified(|built| {
            if built.is_some() {
                return false;
            }
            *built = Some(outcome);
            true
        });
    }

    /// The session's engine while it lives.
    fn engine(&self) -> Option<Arc<SessionEngine>> {
        lock(&self.adopted).engine.upgrade()
    }

    fn session_dir(&self) -> String {
        lock(&self.adopted).session_dir.clone()
    }

    /// The live parent node, when this node is a spawned child.
    fn parent_node(&self) -> Option<Arc<Node>> {
        self.parent.as_ref().and_then(Weak::upgrade)
    }

    /// The id of the session at the top of this node's family (its own for
    /// a root).
    fn root_id(&self) -> String {
        let mut root = self.session_id.clone();
        let mut parent = self.parent_node();
        while let Some(node) = parent {
            root.clone_from(&node.session_id);
            parent = node.parent_node();
        }
        root
    }

    pub(crate) fn is_disposed(&self) -> bool {
        self.disposed.load(Ordering::SeqCst)
    }

    /// Whether the session is a spawned subagent.
    pub(crate) fn is_subagent(&self) -> bool {
        self.parent.is_some()
    }

    fn session_name(&self) -> Option<String> {
        lock(&self.session_name).clone()
    }

    /// The endpoint block a delivered row's `from`/`target` fields carry.
    fn endpoint(&self) -> Value {
        let mut endpoint = json!({
            "activeSessionId": self.session_id,
            "sessionId": self.session_id,
        });
        if let Some(name) = self.session_name() {
            endpoint["sessionName"] = json!(name);
        }
        endpoint
    }

    /// [`Self::endpoint`] with the name the session's transcript holds now:
    /// a root renamed through the daemon is renamed there.
    async fn named_endpoint(&self) -> Value {
        let mut endpoint = self.endpoint();
        if let Some(engine) = self.engine() {
            let name = engine
                .session
                .shared_persistence()
                .lock()
                .await
                .get_session_name();
            if let Some(name) = name.filter(|name| !name.is_empty()) {
                endpoint["sessionName"] = json!(name);
            }
        }
        endpoint
    }

    /// Resolves one direct child by every selector the roster exposes.
    async fn find_child(&self, target: &str) -> Result<Arc<Child>, String> {
        let children: Vec<Arc<Child>> = self.children.lock().await.clone();
        let mut matches = Vec::new();
        for child in &children {
            let name = child.node.session_name();
            if child.rlm_child_id == target
                || child.node.session_id == target
                || name.as_deref() == Some(target)
            {
                matches.push(Arc::clone(child));
            }
        }
        match matches.len() {
            0 => Err(format!(
                "No direct RLM child matches \"{target}\" in the current parent session"
            )),
            1 => Ok(matches.into_iter().next().expect("one match")),
            _ => Err(format!(
                "RLM child selector \"{target}\" is ambiguous in the current parent session"
            )),
        }
    }
}

/// One spawned child: its node and its live state.
pub(crate) struct Child {
    rlm_child_id: String,
    /// Its task's one-line label (the old roster's `label`).
    label: String,
    /// How long its spawn waited for its engine before the task was given
    /// (the old collect's `queued_ms`, there the wait for a boot permit):
    /// 0 for a child opened again.
    queued_ms: u64,
    node: Arc<Node>,
    state: tokio::sync::Mutex<ChildState>,
    /// The status its last `rlm_child_update` published.
    published: Mutex<Option<&'static str>>,
    /// Opened again from the ledger and not run or opened by a client
    /// since: the old daemon's passive ledger child, which the roster lists
    /// as the ledger's row ([`FamilyMember::dormant`]).
    reopened: AtomicBool,
}

impl Child {
    /// Its roster row (see [`Subagents::roster`]).
    async fn row(&self) -> Value {
        let unsettled = child_is_unsettled(self).await;
        let state = self.state.lock().await;
        self.row_of(&state, unsettled)
    }

    /// Its roster row from its `state`, held by the caller, and whether it
    /// has live work (`unsettled`, [`child_is_unsettled`]).
    fn row_of(&self, state: &ChildState, unsettled: bool) -> Value {
        let mut row = json!({
            "id": self.rlm_child_id,
            "activeSessionId": self.node.session_id,
            "sessionName": self
                .node
                .session_name()
                .unwrap_or_else(|| self.rlm_child_id.clone()),
            "label": self.label,
            "status": if unsettled { "running" } else { state.status },
            "durationMs": now_ms().saturating_sub(state.started_at_ms),
            "sessionDir": self.node.session_dir(),
        });
        if let Some(model) = lock(&self.node.adopted).model_selector.clone() {
            row["model"] = json!(model);
        }
        if let Some(answer) = &state.answer_text {
            row["answerPreview"] = json!(pa_core::session_engine::rlm_notices::compact_rlm_text(
                answer
            ));
        }
        if let Some(error) = &state.error {
            row["error"] = json!(error);
        }
        row
    }

    /// Publishes its row as `{"type": "rlm_child_update", "child": row}` on
    /// its parent's `agent/<parent>/stream`, the old worker's child-update
    /// sink: once per status, with `parentId` when the parent is a subagent
    /// itself.
    async fn publish_update(&self) {
        let row = self.row().await;
        self.publish_row(row);
    }

    /// Publishes `row`, its roster row, as [`Self::publish_update`] does.
    fn publish_row(&self, mut row: Value) {
        let status = match row["status"].as_str() {
            Some("running") => "running",
            Some("done") => "done",
            Some("error") => "error",
            Some("cancelled") => "cancelled",
            _ => return,
        };
        if lock(&self.published).replace(status) == Some(status) {
            return;
        }
        let Some(parent) = self.node.parent_node() else {
            return;
        };
        if let Some(parent_id) = &parent.rlm_child_id {
            row["parentId"] = json!(parent_id);
        }
        parent
            .stream
            .publish(&json!({ "type": "rlm_child_update", "child": row }));
    }
}

struct ChildState {
    /// `running` | `done` | `error` | `cancelled`.
    status: &'static str,
    settled: bool,
    /// The full final-answer text, bounded by [`ANSWER_TEXT_MAX_CHARS`].
    answer_text: Option<String>,
    error: Option<String>,
    started_at_ms: u64,
    /// An agent message to the parent arrived since the task was admitted;
    /// the no-reply terminal notice is withheld once set.
    replied_since_task: bool,
    /// The parent's cell collects this child's first settle itself (a
    /// spawn from a task list, `SettleNotice::Withheld`): no notice is
    /// delivered for it. Cleared by that settle, so a later task's settle
    /// is told as any child's.
    notice_withheld: bool,
}

/// How many tool calls the assistant messages on the session's active
/// branch made (the old summary's `toolUseCount`, which its worker counted
/// the same way).
pub(crate) fn branch_tool_calls(manager: &pa_core::session::manager::SessionManager) -> u64 {
    manager
        .get_branch(None)
        .into_iter()
        .map(|entry| {
            let pa_types::session::FileEntry::Message {
                message: pa_types::session::AgentMessage::Assistant(message),
                ..
            } = entry
            else {
                return 0;
            };
            message
                .content
                .iter()
                .filter(|block| matches!(block, pa_types::ai::AssistantContentBlock::ToolCall(_)))
                .count()
        })
        .map(|count| u64::try_from(count).unwrap_or(u64::MAX))
        .sum()
}

/// The tool calls of `node`'s session so far ([`branch_tool_calls`]),
/// `None` before its first or while it has no engine.
async fn tool_use_count(node: &Node) -> Option<u64> {
    let engine = node.engine()?;
    let persistence = engine.session.shared_persistence();
    let count = branch_tool_calls(&*persistence.lock().await);
    (count > 0).then_some(count)
}

/// Milliseconds since the Unix epoch.
fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |since| {
            u64::try_from(since.as_millis()).unwrap_or(u64::MAX)
        })
}

/// Whether one child has live work: not settled, a delivered row waiting on
/// its agent, a turn streaming, or a receipt pending. (Live background bash
/// holds the child's own drive, through [`has_unsettled_rlm_work`]: a child
/// never settles with a live background command.) The quiescence predicate,
/// the collect wait and the roster rows all read this one fact, so a row
/// delivered to a settled child reads unsettled until the child's next task
/// takes it. A disposed child keeps no live work: its verdict stands.
async fn child_is_unsettled(child: &Child) -> bool {
    if child.node.is_disposed() {
        return false;
    }
    if child.node.pending_receipts.load(Ordering::SeqCst) > 0 || !child.state.lock().await.settled {
        return true;
    }
    match child.node.engine() {
        Some(engine) => {
            let agent = engine.session.agent();
            agent.has_queued_messages() || agent.state().await.is_streaming
        }
        None => false,
    }
}

/// Whether subagent work of `node`'s session is unsettled: a child with
/// live work, a pending receipt, a row queued on the session's own agent,
/// or live background bash. The goal and autonomous continuation gates and
/// the drive's return read this one predicate.
pub(crate) async fn has_unsettled_rlm_work(node: &Arc<Node>) -> bool {
    if node.pending_receipts.load(Ordering::SeqCst) > 0 {
        return true;
    }
    for child in node.children.lock().await.iter() {
        if child_is_unsettled(child).await {
            return true;
        }
    }
    node.engine().is_some_and(|engine| {
        engine.session.agent().has_queued_messages() || engine.has_background_bash()
    })
}

/// How far [`drive_to_quiescence`] drives a session.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Rest {
    /// Until the session and its whole subtree are at rest
    /// ([`has_unsettled_rlm_work`]): a subagent's task, and the settle.
    Subtree,
    /// Until no row waits on the session's own agent: a root's wake in the
    /// runtime daemon, which runs the rows delivered to it as the old
    /// daemon's notice turn does and leaves its children to wake it again.
    OwnRows,
}

/// Drives `node`'s session to `rest`: runs the delivered rows as turns
/// (through the turn-boundary pair), waits out unsettled children (for
/// [`Rest::Subtree`]), and returns once the session is idle with an empty
/// queue (and a settled subtree); whether any turn ran.
///
/// # Errors
///
/// A turn, or the boundary around it, failed, or a late receipt could not
/// be recorded; the text is the reason.
pub(crate) async fn drive_to_quiescence(
    node: &Arc<Node>,
    engine: &Arc<SessionEngine>,
    boundary: &mut TurnBoundary,
    model: &Model,
    api_key: Option<String>,
    global_harness_dir: PathBuf,
    rest: Rest,
) -> Result<bool, String> {
    let mut drained = false;
    loop {
        if node.is_disposed() {
            return Ok(drained);
        }
        // The wake registers before the checks: a settle or delivery that
        // lands mid-scan still wakes the parked drive.
        let notified = node.activity.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();
        if let Some(error) = lock(&node.late_receipt_error).clone() {
            return Err(error);
        }
        let agent = engine.session.agent();
        let streaming = agent.state().await.is_streaming;
        if !streaming && agent.has_queued_messages() {
            // A subagent runs the turn in a run slot ([`slots`]); its task,
            // cancelled while it waits for one, runs no more.
            let slot = match node.tree.upgrade().filter(|_| node.is_subagent()) {
                Some(tree) => match node.run_slot.turn(&tree.slots).await {
                    Some(slot) => Some(slot),
                    None => return Ok(drained),
                },
                None => None,
            };
            boundary
                .run_pre_turn(engine, model, api_key.clone())
                .await?;
            agent
                .continue_run()
                .await
                .map_err(|error| format!("{error:#}"))?;
            agent.wait_for_idle().await;
            boundary
                .run_at_settled_turn(engine, model, api_key.clone(), global_harness_dir.clone())
                .await?;
            drop(slot);
            drained = true;
            continue;
        }
        let at_rest = !streaming
            && match rest {
                Rest::Subtree => !has_unsettled_rlm_work(node).await,
                // No row waits: the branch above would have run it.
                Rest::OwnRows => true,
            };
        if at_rest {
            // A settle that landed mid-scan fired the armed wake: poll it
            // once instead of returning a false quiescence (the zero timeout
            // is the one non-blocking poll).
            if tokio::time::timeout(std::time::Duration::ZERO, notified.as_mut())
                .await
                .is_ok()
            {
                continue;
            }
            return Ok(drained);
        }
        notified.await;
    }
}

/// Settles one child after its task: captures its last assistant text as
/// the answer, publishes the verdict, delivers the no-reply notice or the
/// failure row to the parent, and fires the parent's activity. A terminal
/// assistant row that stopped on a provider error settles failed like a
/// failed task. A row delivered to the child since its task took its last
/// one starts its next task, with the trust of the one that ended.
/// How a child's task ended short of its answer: the roster's `error`
/// for a failed one, `cancelled` (as the old daemon's) for a cancelled one,
/// and why.
struct RunCut {
    status: &'static str,
    error: String,
}

impl RunCut {
    fn failed(error: String) -> Self {
        RunCut {
            status: "error",
            error,
        }
    }
}

#[expect(
    clippy::too_many_lines,
    reason = "a settle reads in its order: the answer, the return's edge, the state and notice, the wake"
)]
async fn settle_child(child: &Arc<Child>, cut: Option<RunCut>, trust: Trust) {
    let engine = child.node.engine();
    // The last assistant row: its text is the answer the collect envelope
    // and the no-reply notice carry; a provider-error stop on it is the
    // terminal error.
    let last = match &engine {
        Some(engine) => engine.session.last_assistant_message().await,
        None => None,
    };
    let (answer, terminal_error) =
        if let Some(pa_types::session::AgentMessage::Assistant(assistant)) = last {
            let text = assistant
                .content
                .iter()
                .filter_map(|block| match block {
                    pa_types::ai::AssistantContentBlock::Text(text) => Some(text.text.clone()),
                    pa_types::ai::AssistantContentBlock::Thinking(_)
                    | pa_types::ai::AssistantContentBlock::ToolCall(_) => None,
                })
                .collect::<String>();
            let terminal_error =
                (assistant.stop_reason == pa_types::ai::StopReason::Error).then(|| {
                    assistant
                        .error_message
                        .unwrap_or_else(|| "Assistant response failed".to_string())
                });
            ((!text.is_empty()).then_some(text), terminal_error)
        } else {
            (None, None)
        };
    let name = child
        .node
        .session_name()
        .unwrap_or_else(|| child.rlm_child_id.clone());
    let parent = child.node.parent_node();
    // The parent's semantic-edge ledger records a child's return (its last
    // committed request, read from the child's own ledger off the runtime's
    // threads) before the parent hears the settle, so the edge precedes the
    // request the notice starts; a cancelled run never returns.
    let returns = match (
        cut.as_ref().is_some_and(|cut| cut.status == "cancelled"),
        parent
            .as_ref()
            .and_then(|parent| parent.engine())
            .and_then(|engine| engine.session.semantic_edges()),
    ) {
        (false, Some(recorder)) => {
            let ledger =
                semantic_edge_ledger_path(Some(Path::new(&child.node.session_dir())), None);
            let last_committed = tokio::task::spawn_blocking(move || {
                ledger.as_deref().and_then(last_committed_request_id)
            })
            .await
            .ok()
            .flatten();
            Some((recorder, last_committed))
        }
        (true, _) | (false, None) => None,
    };
    // Whether the child's turn still streams, for its published row (read
    // before its state is held, as `child_is_unsettled` reads it).
    let streaming = match &engine {
        Some(engine) => engine.session.agent().state().await.is_streaming,
        None => false,
    };
    // Whether the parent was given a notice: it takes it as a delivered row.
    let notified = {
        let mut state = child.state.lock().await;
        if state.settled || child.node.is_disposed() {
            return;
        }
        state.settled = true;
        if let Some((recorder, last_committed)) = returns {
            recorder.record_child_returned(&child.node.session_id, last_committed);
        }
        state.answer_text = answer.map(|text| cap_text(&text, ANSWER_TEXT_MAX_CHARS));
        let notice = if let Some(cut) = cut.or(terminal_error.map(RunCut::failed)) {
            state.status = cut.status;
            state.error = Some(cut.error.clone());
            Some(create_rlm_child_failure_message(
                &child.rlm_child_id,
                &name,
                &cut.error,
                now_ms(),
            ))
        } else {
            state.status = "done";
            // The runtime daemon's display entry reads completed before the
            // parent hears the settle (the old daemon's order).
            if let Some(family) = child
                .node
                .tree
                .upgrade()
                .as_ref()
                .and_then(|tree| tree.daemon())
            {
                family
                    .completed(child.node.session_dir(), child.rlm_child_id.clone())
                    .await;
            }
            (!state.replied_since_task).then(|| {
                create_rlm_child_terminal_notice(
                    &RlmChildTerminalNotice::CompletedWithoutReply {
                        child_id: child.rlm_child_id.clone(),
                        session_name: name.clone(),
                        last_assistant_text_preview: state
                            .answer_text
                            .as_deref()
                            .map(compact_rlm_text),
                    },
                    now_ms(),
                )
            })
        };
        // A child its parent's cell collects itself is told in that cell's
        // table, not by a notice.
        let withheld = std::mem::take(&mut state.notice_withheld);
        let notice = notice.filter(|_| !withheld);
        // The notice queues on the parent's agent while this lock is held:
        // every reader of `settled` reads it under this same lock, so none
        // can observe the settled child before the parent's queue holds its
        // row.
        let notified = match (&parent, notice) {
            (Some(parent), Some(notice)) => serde_json::to_value(notice)
                .map_err(|error| anyhow::anyhow!("the notice failed its wire conversion: {error}"))
                .and_then(|value| deliver_row(parent, value, Delivery::Steer))
                .inspect_err(|error| {
                    tracing::error!("an RLM child notice was not delivered: {error:#}");
                })
                .is_ok(),
            (None, _) | (_, None) => false,
        };
        if engine
            .as_ref()
            .is_some_and(|engine| engine.session.agent().has_queued_messages())
        {
            retask(child, &mut state, trust);
        }
        // The settled row goes out on the parent's stream while this lock is
        // held, as the notice queues: a collect reads `settled` under it, so
        // the parent's cell never returns a settled child ahead of its
        // `rlm_child_update`.
        let unsettled = !state.settled
            || streaming
            || child.node.pending_receipts.load(Ordering::SeqCst) > 0
            || engine
                .as_ref()
                .is_some_and(|engine| engine.session.agent().has_queued_messages());
        child.publish_row(child.row_of(&state, unsettled));
        notified
    };
    if let Some(parent) = parent {
        parent.activity.notify_waiters();
        if notified {
            wake_on_delivery(&parent, trust).await;
        }
    }
}

/// Starts a settled child's next task over the rows delivered to it: its
/// state reads running again, and an empty input on `agent/<child>/input`
/// (with `trust`) queues the task. The caller holds the child's state.
fn retask(child: &Child, state: &mut ChildState, trust: Trust) {
    child.reopened.store(false, Ordering::SeqCst);
    state.settled = false;
    state.status = "running";
    state.started_at_ms = now_ms();
    state.error = None;
    if let Err(error) = wake(&child.node, trust, /*priority*/ None) {
        tracing::error!(
            "subagent {} was not given its next task: {error:#}",
            child.rlm_child_id
        );
    }
}

/// Has `node`'s session take a row just delivered to it, with `trust`: a
/// settled child is given its next task over it; a root in the runtime
/// daemon is woken by a `Steer` empty input (a running turn that still
/// reads steering takes it, otherwise it runs as its own task over the
/// rows, the old daemon's notice turn). A root in a headless run leaves it
/// to its settle.
async fn wake_on_delivery(node: &Arc<Node>, trust: Trust) {
    let Some(parent) = node.parent_node() else {
        let in_daemon = node
            .tree
            .upgrade()
            .is_some_and(|tree| tree.daemon().is_some());
        if in_daemon && !node.is_disposed() {
            if let Err(error) = wake(node, trust, Some(Priority::Steer)) {
                tracing::error!(
                    "session {} was not woken for its delivered row: {error:#}",
                    node.session_id
                );
            }
        }
        return;
    };
    for child in parent.children.lock().await.iter() {
        if Arc::ptr_eq(&child.node, node) {
            let mut state = child.state.lock().await;
            if state.settled && !node.is_disposed() {
                retask(child, &mut state, trust);
            }
        }
    }
}

/// Queues a task on `node`'s session that runs the rows delivered to it: an
/// empty input on its `agent/<id>/input`, with `trust` and `priority` (the
/// route's when `None`).
fn wake(node: &Node, trust: Trust, priority: Option<Priority>) -> anyhow::Result<()> {
    let tree = node
        .tree
        .upgrade()
        .ok_or_else(|| anyhow::anyhow!("the runtime is not running"))?;
    let input = AgentInput {
        text: String::new(),
        images: Vec::new(),
        priority,
    };
    tree.outbox.send(NewEvent {
        topic: Topic::new(format!("agent/{}/input", node.session_id))?,
        source: node.parent_node().map_or_else(
            || node.session_id.clone(),
            |parent| parent.session_id.clone(),
        ),
        session: Some(node.session_id.clone()),
        payload: serde_json::to_value(input)?,
        trust,
        cause: None,
        reply: None,
    });
    Ok(())
}

/// Where a delivered row goes on its session's agent.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Delivery {
    /// Steered: a streaming session takes it at its next turn boundary.
    Steer,
    /// Queued behind the running turn: the agent takes it once that turn
    /// would end.
    FollowUp,
}

/// Delivers one custom row to a node's session: puts its loop form on the
/// agent as `delivery` says (the quiescence drive runs it when idle), then
/// fires the node's activity. One delivery path for tasks, replies, notices
/// and messages alike.
fn deliver_row(node: &Arc<Node>, row: Value, delivery: Delivery) -> anyhow::Result<()> {
    let _delivery_guard = lock(&node.delivery_gate);
    if node.is_disposed() {
        anyhow::bail!("Cannot deliver to a disposed inline session");
    }
    let custom: CustomMessage = serde_json::from_value(row).map_err(|error| {
        anyhow::anyhow!("the delivered row failed its wire conversion: {error}")
    })?;
    let engine = node
        .engine()
        .ok_or_else(|| anyhow::anyhow!("the target session is not running"))?;
    let loop_row = custom_message_to_loop_row(&custom)
        .ok_or_else(|| anyhow::anyhow!("the delivered row failed its loop conversion"))?;
    match delivery {
        Delivery::Steer => engine.session.agent().steer(loop_row),
        Delivery::FollowUp => engine.session.agent().follow_up(loop_row),
    }
    node.stream.queue_changed();
    node.activity.notify_waiters();
    Ok(())
}

/// Ends one child and its subtree: each is marked disposed, its tasks end
/// (a running turn is aborted), its kernel is disposed with a final
/// namespace snapshot, and its session closes. No child kernel outlives
/// the run.
async fn dispose_child(child: &Arc<Child>) {
    let mut pending = vec![Arc::clone(child)];
    while let Some(current) = pending.pop() {
        let node = &current.node;
        {
            let _delivery_guard = lock(&node.delivery_gate);
            node.disposed.store(true, Ordering::SeqCst);
        }
        // A passive child is never built now: whoever waits for its build
        // hears so.
        node.built(Err(
            "the subagent was disposed before it was built".to_string()
        ));
        node.activity.notify_waiters();
        let tree = node.tree.upgrade();
        let control = tree.as_ref().and_then(|tree| tree.control().ok());
        if let Some(control) = &control {
            if let Err(error) = control.cancel(&node.session_id).await {
                tracing::error!(
                    "subagent {}'s tasks did not end: {error:#}",
                    current.rlm_child_id
                );
            }
        }
        if let Some(engine) = node.engine() {
            engine.dispose_kernel().await;
        }
        if let Some(control) = &control {
            control.close(&node.session_id).await;
        }
        // Closed: its transcript's catalog state is written beside it, as
        // the old child worker's lease release wrote it, so the next read
        // folds only what is appended later.
        let session_file = lock(&node.adopted).session_file.clone();
        if let Some(file) = session_file {
            let written = tokio::task::spawn_blocking(move || {
                pa_core::session::catalog::write_info_sidecar(Path::new(&file));
            })
            .await;
            if let Err(error) = written {
                tracing::warn!(
                    "subagent {}'s catalog sidecar panicked: {error}",
                    current.rlm_child_id
                );
            }
        }
        if let Some(tree) = &tree {
            if let Some(attached) = tree.attached.get() {
                lock(&attached.registry)
                    .remove(&format!("{SUBSCRIPTION_PREFIX}{}", node.session_id));
            }
            lock(&tree.nodes).remove(&node.session_id);
        }
        pending.extend(std::mem::take(&mut *node.children.lock().await));
    }
}

/// A crash ended `root`'s lifetime: in the runtime daemon its subagents'
/// sessions are closed (a stop: their ledger edges stay, nothing is
/// tombstoned), and its family is opened again from the ledger as settled
/// children ([`Subagents::reopen_children`]), a run a child was running
/// listed as failed, as the old supervisor's death close and the rebuilt
/// worker's reseed do. `root` itself takes children again. A headless run
/// keeps its children.
pub(crate) async fn close_children_after_crash(root: &Arc<Node>) {
    let Some(tree) = root.tree.upgrade() else {
        return;
    };
    if tree.daemon().is_none() {
        return;
    }
    let children = std::mem::take(&mut *root.children.lock().await);
    if children.is_empty() {
        return;
    }
    for child in children {
        dispose_child(&child).await;
    }
    root.activity.notify_waiters();
    if let Err(error) = tree.reopen_children(&root.session_id).await {
        tracing::warn!(
            "session {}'s subagents were not opened again after its crash: {error:#}",
            root.session_id
        );
    }
}

/// Ends every subagent of `root`'s session; nothing is delivered to it
/// afterwards.
pub(crate) async fn dispose(root: &Arc<Node>) {
    {
        let _delivery_guard = lock(&root.delivery_gate);
        root.disposed.store(true, Ordering::SeqCst);
    }
    root.activity.notify_waiters();
    let children = std::mem::take(&mut *root.children.lock().await);
    for child in children {
        dispose_child(&child).await;
    }
}
