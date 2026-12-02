//! A session lifetime's workspace checkpoints, as the old worker keeps them
//! (pa-core's `session::checkpoints`, the store both daemons share): each
//! prompt's turn captures the workspace before it runs and records it, with
//! the workspace as the turn settled, on the entries the turn appended; a
//! `session.navigate_tree` with `restoreFiles` rewinds the files to its
//! target's record.
//!
//! The store is opened for the transcript the session runs on (its header's
//! id: a fork or an import is a store of its own) in the lifetime's working
//! directory, at the first turn or rewind; a session kept in memory or a
//! subagent keeps none (a subagent's writes land in its parent turn's
//! record), and a workspace that cannot be checkpointed (not a project
//! directory, git missing, a capture past its timeout) turns them off for
//! the lifetime, its reason kept for the rewind's reply. A task records each
//! stretch of turns it runs: the prompt's turn, then whatever ran after it
//! settled (a steer read late, the goal's and autonomous continuations), and
//! a wake's turns over the rows delivered to the session. Every git call runs
//! on a blocking thread.

use std::io::Write;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, Context};
use pa_core::session::checkpoints::{CheckpointStore, RewindTarget};
use pa_core::session_engine::checkpoint_host::{
    CheckpointRestore, WorkspaceCheckpoint, WorkspaceCheckpointController,
};
use pa_core::session_engine::engine::SessionEngine;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::lock;

/// One lifetime's checkpoints.
pub(crate) struct Checkpoints {
    agent_dir: PathBuf,
    cwd: PathBuf,
    /// The transcript the store was opened for and the store, or why the
    /// workspace cannot be checkpointed after a failed open or capture.
    slot: Mutex<Option<(String, Opened)>>,
}

/// A transcript's store, or why the workspace cannot be checkpointed.
type Opened = Result<Arc<CheckpointStore>, String>;

/// A turn's opening capture, recorded by [`Checkpoints::settle`].
pub(crate) struct TurnOpening {
    store: Arc<CheckpointStore>,
    leaf_before: Option<String>,
    tree: String,
}

impl Checkpoints {
    pub(crate) fn new(agent_dir: PathBuf, cwd: PathBuf) -> Self {
        Checkpoints {
            agent_dir,
            cwd,
            slot: Mutex::new(None),
        }
    }

    /// The store of the transcript `session_id`, opened on first use, or
    /// why the workspace cannot be checkpointed. Blocking (git).
    fn store(&self, session_id: &str) -> Opened {
        let mut slot = lock(&self.slot);
        if let Some((_, opened)) = slot.as_ref().filter(|(id, _)| id == session_id) {
            return opened.clone();
        }
        let opened = CheckpointStore::open(&self.agent_dir, &self.cwd, session_id)
            .map(Arc::new)
            .map_err(|error| {
                tracing::info!(
                    "workspace checkpoints off for {}: {error:#}",
                    self.cwd.display()
                );
                format!("workspace checkpoints are off: {error:#}")
            });
        *slot = Some((session_id.to_string(), opened.clone()));
        opened
    }

    /// Turns the checkpoints off for transcript `session_id` after `error`.
    fn off(&self, session_id: &str, error: &anyhow::Error) {
        tracing::info!("workspace checkpoints off for this session: {error:#}");
        *lock(&self.slot) = Some((
            session_id.to_string(),
            Err(format!("workspace checkpoints are off: {error:#}")),
        ));
    }

    /// Captures the workspace before a turn of `engine` runs.
    pub(crate) async fn begin(self: &Arc<Self>, engine: &SessionEngine) -> Option<TurnOpening> {
        let (session_id, leaf_before) = {
            let manager = engine.session.shared_persistence();
            let manager = manager.lock().await;
            manager.get_session_file()?;
            (
                manager.get_session_id().to_string(),
                manager.get_leaf_id().map(str::to_string),
            )
        };
        let checkpoints = Arc::clone(self);
        tokio::task::spawn_blocking(move || {
            let store = checkpoints.store(&session_id).ok()?;
            match store.capture() {
                Ok(tree) => Some(TurnOpening {
                    store,
                    leaf_before,
                    tree,
                }),
                Err(error) => {
                    checkpoints.off(&session_id, &error);
                    None
                }
            }
        })
        .await
        .ok()
        .flatten()
    }

    /// Records the turns since `opening` on their first appended entry and
    /// their new leaf, and answers the opening of the next stretch (the
    /// workspace as these settled); turns that appended nothing record
    /// nothing and the stretch goes on from `opening`.
    pub(crate) async fn settle(
        opening: TurnOpening,
        engine: &SessionEngine,
    ) -> Option<TurnOpening> {
        let (first, leaf) = {
            let manager = engine.session.shared_persistence();
            let manager = manager.lock().await;
            let branch = manager.get_branch(None);
            let start = match opening.leaf_before.as_deref() {
                Some(leaf) => branch
                    .iter()
                    .position(|entry| entry.id() == Some(leaf))
                    .map(|at| at + 1),
                None => Some(0),
            };
            let first = start
                .and_then(|at| branch.get(at))
                .and_then(|entry| entry.id())
                .map(str::to_string);
            (first, manager.get_leaf_id().map(str::to_string))
        };
        let (Some(first), Some(leaf)) = (first, leaf) else {
            return Some(opening);
        };
        let store = Arc::clone(&opening.store);
        let recorded = tokio::task::spawn_blocking(move || {
            opening
                .store
                .record_turn(&opening.tree, &first, &leaf)
                .map(|tree| (leaf, tree))
        })
        .await;
        match recorded {
            Ok(Ok((leaf, tree))) => Some(TurnOpening {
                store,
                leaf_before: Some(leaf),
                tree,
            }),
            Ok(Err(error)) => {
                tracing::info!("workspace checkpoint skipped: {error:#}");
                None
            }
            Err(error) => {
                tracing::info!("workspace checkpoint's thread failed: {error}");
                None
            }
        }
    }

    /// Rewinds the files for a navigation of transcript `session_id` that
    /// moved its leaf from `old_leaf` to `new_leaf` onto `target` (with
    /// `ancestors`, its parent first): the reply's `files`, `{error}` when
    /// the workspace cannot be checkpointed, or `None` when nothing at or
    /// before the target was recorded.
    pub(crate) async fn rewind(
        self: &Arc<Self>,
        session_id: String,
        target: &Value,
        ancestors: Vec<String>,
        old_leaf: Option<String>,
        new_leaf: Option<String>,
    ) -> Option<Value> {
        let id = target["id"].as_str()?.to_string();
        // The workspace before a prompt-like entry (the navigation lands on
        // its parent: `navigation::navigation_point`), or at any other.
        let prompt = pa_core::session::navigation::user_row_text(target).is_some()
            || target["type"] == "custom_message";
        let checkpoints = Arc::clone(self);
        tokio::task::spawn_blocking(move || {
            let store = match checkpoints.store(&session_id) {
                Ok(store) => store,
                Err(reason) => return Some(serde_json::json!({ "error": reason })),
            };
            let target = if prompt {
                RewindTarget::BeforePrompt(&id)
            } else {
                RewindTarget::At(&id)
            };
            store.rewind(target, &ancestors, old_leaf.as_deref(), new_leaf.as_deref())
        })
        .await
        .unwrap_or_else(|error| Some(serde_json::json!({ "error": format!("{error}") })))
    }
}

/// The kernel's `checkpoint.*` store for one lifetime
/// (`pa_core::session_engine::checkpoint_host`), on the lifetime's
/// [`Checkpoints`] as the old worker's was: a checkpoint is a captured tree
/// plus a row in the transcript's own `<session>.repl.jsonl`, so another
/// session's checkpoints and the per-turn rewind records are never found by
/// id, and a restore writes only inside the store's workspace.
#[derive(Default)]
pub(crate) struct KernelCheckpoints {
    /// The lifetime's checkpoints and the id of the transcript it runs on,
    /// once its engine is built (the id `None` for an unsaved session).
    adopted: OnceLock<(Arc<Checkpoints>, TranscriptId)>,
}

/// Reads the id of the transcript a lifetime runs on.
type TranscriptId = Box<dyn Fn() -> Option<String> + Send + Sync>;

/// One checkpoint row in the session's log.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct ReplRow {
    id: String,
    label: String,
    tree: String,
    created_at_ms: u64,
}

impl KernelCheckpoints {
    /// Takes the lifetime's `checkpoints`, and reads the transcript id from
    /// `engine`, held weakly (the engine holds this store through its
    /// kernel's handlers).
    pub(crate) fn adopt(&self, checkpoints: Arc<Checkpoints>, engine: &Arc<SessionEngine>) {
        let engine = Arc::downgrade(engine);
        let transcript: TranscriptId = Box::new(move || {
            let engine = engine.upgrade()?;
            let manager = engine.session.shared_persistence();
            // The kernel's requests run on a blocking thread.
            let manager = manager.blocking_lock();
            manager.get_session_file()?;
            Some(manager.get_session_id().to_string())
        });
        let _ = self.adopted.set((checkpoints, transcript));
    }

    fn store(&self) -> anyhow::Result<Arc<CheckpointStore>> {
        self.adopted
            .get()
            .and_then(|(checkpoints, transcript)| {
                transcript().map(|transcript| checkpoints.store(&transcript))
            })
            .ok_or_else(|| {
                anyhow!(
                    "this session's workspace cannot be checkpointed (an unsaved session or a \
                     subagent)"
                )
            })?
            .map_err(|reason| anyhow!(reason))
    }

    /// This session's rows, oldest first (a torn last line is skipped).
    fn rows(store: &CheckpointStore) -> Vec<ReplRow> {
        std::fs::read_to_string(store.repl_log())
            .unwrap_or_default()
            .lines()
            .filter_map(|line| serde_json::from_str(line).ok())
            .collect()
    }

    fn tree(store: &CheckpointStore, id: &str) -> anyhow::Result<String> {
        Self::rows(store)
            .into_iter()
            .find(|row| row.id == id)
            .map(|row| row.tree)
            .ok_or_else(|| anyhow!("this session has no checkpoint {id:?}"))
    }
}

impl WorkspaceCheckpointController for KernelCheckpoints {
    fn create(&self, label: &str) -> anyhow::Result<WorkspaceCheckpoint> {
        let store = self.store()?;
        let tree = store.capture().context("capture the workspace")?;
        let label = match label.trim() {
            "" => format!("checkpoint {}", Self::rows(&store).len() + 1),
            label => label.to_string(),
        };
        let row = ReplRow {
            id: uuid::Uuid::new_v4().simple().to_string()[..12].to_string(),
            label,
            tree,
            created_at_ms: SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map_or(0, |since| {
                    u64::try_from(since.as_millis()).unwrap_or(u64::MAX)
                }),
        };
        let mut file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(store.repl_log())?;
        writeln!(file, "{}", serde_json::to_string(&row)?)?;
        Ok(WorkspaceCheckpoint {
            id: row.id,
            label: row.label,
            created_at_ms: row.created_at_ms,
        })
    }

    fn list(&self) -> anyhow::Result<Vec<WorkspaceCheckpoint>> {
        let store = self.store()?;
        Ok(Self::rows(&store)
            .into_iter()
            .map(|row| WorkspaceCheckpoint {
                id: row.id,
                label: row.label,
                created_at_ms: row.created_at_ms,
            })
            .collect())
    }

    fn changes(&self, id: &str) -> anyhow::Result<Vec<String>> {
        let store = self.store()?;
        let tree = Self::tree(&store, id)?;
        let now = store.capture()?;
        Ok(store
            .diff(&now, &tree)?
            .into_iter()
            .map(|(path, _)| path)
            .collect())
    }

    fn restore(&self, id: &str) -> anyhow::Result<CheckpointRestore> {
        let store = self.store()?;
        let tree = Self::tree(&store, id)?;
        // No baseline: the user confirmed the full list of paths `changes` named.
        let (_, restored, _) = store.restore(&tree, None)?;
        Ok(CheckpointRestore { restored })
    }

    fn restore_enabled(&self) -> bool {
        self.adopted.get().is_some_and(|(checkpoints, _)| {
            pa_core::settings::SettingsManager::create(
                checkpoints.cwd.clone(),
                &checkpoints.agent_dir,
            )
            .get_repl_can_restore_checkpoints()
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The kernel store of transcript `transcript` in `workspace`.
    fn kernel(
        root: &std::path::Path,
        workspace: &std::path::Path,
        transcript: &str,
    ) -> KernelCheckpoints {
        let kernel = KernelCheckpoints::default();
        let transcript = transcript.to_string();
        let checkpoints = Arc::new(Checkpoints::new(
            root.join("agent"),
            workspace.to_path_buf(),
        ));
        let _ = kernel
            .adopted
            .set((checkpoints, Box::new(move || Some(transcript.clone()))));
        kernel
    }

    /// A git workspace at `<root>/<name>` and its lifetime's kernel store,
    /// on transcript `transcript`.
    fn project(
        root: &std::path::Path,
        name: &str,
        transcript: &str,
    ) -> (KernelCheckpoints, PathBuf) {
        let workspace = root.join(name);
        std::fs::create_dir_all(&workspace).unwrap();
        let init = pa_types::session_scope::std_command("git")
            .args(["init", "-q"])
            .current_dir(&workspace)
            .status();
        assert!(init.unwrap().success());
        std::fs::write(workspace.join("main.rs"), "v1\n").unwrap();
        (kernel(root, &workspace, transcript), workspace)
    }

    /// A checkpoint restores the model's own edits (rewrites, removals,
    /// additions) after the changed paths are previewed, and another
    /// session never finds it by id.
    #[test]
    fn a_checkpoint_restores_the_workspace_and_stays_in_its_session() {
        let root = tempfile::tempdir().unwrap();
        let (checkpoints, workspace) = project(root.path(), "project", "one");
        let taken = checkpoints.create("before refactor").unwrap();
        assert_eq!(checkpoints.list().unwrap(), vec![taken.clone()]);
        std::fs::write(workspace.join("main.rs"), "v2\n").unwrap();
        std::fs::create_dir_all(workspace.join("new")).unwrap();
        std::fs::write(workspace.join("new/added.rs"), "new\n").unwrap();
        let mut changes = checkpoints.changes(&taken.id).unwrap();
        changes.sort();
        assert_eq!(
            changes,
            vec!["main.rs".to_string(), "new/added.rs".to_string()]
        );
        assert_eq!(
            checkpoints.restore(&taken.id).unwrap(),
            CheckpointRestore { restored: 2 }
        );
        assert_eq!(
            std::fs::read_to_string(workspace.join("main.rs")).unwrap(),
            "v1\n"
        );
        assert!(!workspace.join("new").exists());

        // The same workspace in another session: its own (empty) list, the id unknown.
        let other = kernel(root.path(), &workspace, "two");
        assert_eq!(other.list().unwrap(), Vec::new());
        assert_eq!(
            other.restore(&taken.id).unwrap_err().to_string(),
            format!("this session has no checkpoint {:?}", taken.id)
        );
    }

    /// The restore gate reads the global settings only: on until they turn it off.
    #[test]
    fn the_restore_gate_follows_the_global_setting() {
        let root = tempfile::tempdir().unwrap();
        let agent_dir = root.path().join("agent");
        std::fs::create_dir_all(&agent_dir).unwrap();
        let (checkpoints, _) = project(root.path(), "project", "one");
        assert!(checkpoints.restore_enabled());
        std::fs::write(
            agent_dir.join("settings.json"),
            r#"{ "replCanRestoreCheckpoints": false }"#,
        )
        .unwrap();
        assert!(!checkpoints.restore_enabled());
    }
}
