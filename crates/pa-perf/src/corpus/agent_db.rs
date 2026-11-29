//! The corpus's pre-imported agent database: what a real agent dir holds
//! after its first boot. A daemon's boot import (`pa_core::session::boot_import`)
//! copies every JSONL transcript and agent-state file into `agent.db` once;
//! a corpus without the database would make every measured launch pay that
//! one-time migration again.
//!
//! The database is built once per corpus by the product's own import
//! functions, the ones the boot import runs, in its order
//! (`pa_core::session::store::import_session_trees`, then
//! `pa_core::agent_state::import_agent_state`), in a child `pa-perf`
//! process: the transcript store is process-wide, chosen once per process,
//! so each corpus's import runs in a process of its own whose store is
//! that corpus's `agent.db`. The warm corpus's window-cache sidecars are
//! written in the same process after the import, so they are certified
//! against the database's transcripts, as a real store's are after its
//! migration. The parent then moves the database files out of the agent
//! dir into `<root>/agent-db/` (the pristine snapshot the bench restores
//! before each launch) and records which corpus files the import moved
//! (it makes each read-only once its copy commits).

use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;

use anyhow::Context;
use serde::{Deserialize, Serialize};

use super::{CacheMode, CorpusOptions, Manifest};

/// The snapshot directory under the corpus root, outside the agent dir the
/// product writes.
const SNAPSHOT_DIR: &str = "agent-db";

/// The hidden `pa-perf` subcommand the child process runs.
pub const IMPORT_COMMAND: &str = "import-agent-db";

/// The corpus's pre-imported agent database, as the manifest records it.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentDb {
    /// The pristine database files (`agent.db` and its write-ahead log),
    /// absolute, under `<root>/agent-db/`; the bench copies each into the
    /// agent dir under its own name before a launch that starts imported.
    pub snapshot: Vec<PathBuf>,
    /// The corpus files the import moved into the database, each made
    /// read-only once its copy committed: the cold-import scenario's
    /// completion is every one of them read-only again.
    pub imported: Vec<PathBuf>,
}

/// Generate the corpus ([`super::generate`]), then build its agent database:
/// run the import in a child `importer` process (the `pa-perf` binary),
/// move the database into the snapshot directory, and record it in the
/// rewritten manifest.
///
/// # Errors
///
/// Propagates generation, import and filesystem failures.
pub fn build(options: &CorpusOptions, importer: &Path) -> anyhow::Result<Manifest> {
    import(super::generate(options)?, options.cache, importer)
}

/// Build the agent database of the generated corpus `manifest` describes
/// (see [`build`]) with `cache` its warm-up mode.
///
/// # Errors
///
/// Propagates import and filesystem failures.
pub(crate) fn import(
    mut manifest: Manifest,
    cache: CacheMode,
    importer: &Path,
) -> anyhow::Result<Manifest> {
    let root = manifest
        .paths
        .manifest_file
        .parent()
        .context("the manifest lives in the corpus root")?
        .to_path_buf();
    let agent_dir = manifest.paths.agent_dir.clone();
    let frozen_before = read_only(&manifest.files)?;
    anyhow::ensure!(
        frozen_before.is_empty(),
        "generated corpus files are read-only before the import: {frozen_before:?}"
    );
    let mut command = std::process::Command::new(importer);
    command
        .arg(IMPORT_COMMAND)
        .arg("--corpus")
        .arg(&root)
        .arg("--cache")
        .arg(crate::report::profile_key_cache(cache))
        // The daemon the bench runs sees a clean environment; so does the
        // import (no `PRIME_AGENT_TRANSCRIPT_DB_DIR` moving the database
        // out of the corpus, no `PRIME_AGENT_SESSION_DIR` adding a tree).
        .env_clear()
        .env("DO_NOT_TRACK", "1")
        .current_dir(&root);
    for carry in ["PATH", "HOME", "TMPDIR"] {
        if let Some(value) = std::env::var_os(carry) {
            command.env(carry, value);
        }
    }
    let status = command
        .status()
        .with_context(|| format!("run {} {IMPORT_COMMAND}", importer.display()))?;
    anyhow::ensure!(
        status.success(),
        "the agent database import exited with {status}"
    );

    let snapshot_dir = root.join(SNAPSHOT_DIR);
    std::fs::create_dir_all(&snapshot_dir)?;
    let mut snapshot = Vec::new();
    let database_files = [
        database_file().to_string(),
        format!("{}-wal", database_file()),
    ];
    for name in database_files {
        let live = agent_dir.join(&name);
        if !live.exists() {
            continue;
        }
        let kept = snapshot_dir.join(&name);
        std::fs::rename(&live, &kept)
            .with_context(|| format!("move {} into the snapshot", live.display()))?;
        snapshot.push(kept);
    }
    // The shared-memory index is rebuilt by the next opener.
    let _ = std::fs::remove_file(agent_dir.join(format!("{}-shm", database_file())));
    anyhow::ensure!(
        snapshot
            .first()
            .is_some_and(|file| file.ends_with(database_file())),
        "the import left no {} in {}",
        database_file(),
        agent_dir.display()
    );
    let moved = read_only(&manifest.files)?;
    anyhow::ensure!(
        !moved.is_empty(),
        "the import moved no corpus file into the database"
    );
    manifest.files = super::collect_files(&root)?;
    manifest.agent_db = Some(AgentDb {
        snapshot,
        imported: moved,
    });
    std::fs::write(
        &manifest.paths.manifest_file,
        serde_json::to_string_pretty(&manifest)?,
    )?;
    Ok(manifest)
}

/// The child side ([`IMPORT_COMMAND`]): select the corpus's own transcript
/// store for this process, run the boot import's transcript and agent-state
/// imports to completion, then (warm corpora) write the window-cache
/// sidecars against the imported transcripts.
///
/// # Errors
///
/// The store is not the corpus's database, or an import failed or skipped a
/// file.
pub fn run_import(root: &Path, cache: CacheMode) -> anyhow::Result<()> {
    use pa_core::session::store;

    let manifest: Manifest = serde_json::from_slice(&std::fs::read(root.join("corpus.json"))?)
        .context("parse the corpus manifest")?;
    let agent_dir = &manifest.paths.agent_dir;
    anyhow::ensure!(
        store::use_agent_dir(agent_dir),
        "this process already chose its transcript store"
    );
    anyhow::ensure!(
        store::database() == Some(agent_dir.join(store::DATABASE_FILE).as_path()),
        "the transcript store is not {}/{}: {:?}",
        agent_dir.display(),
        store::DATABASE_FILE,
        store::database()
    );
    let stopping = AtomicBool::new(false);
    let transcripts = store::import_session_trees(agent_dir, &stopping)
        .context("the transcript import did not run")?;
    anyhow::ensure!(
        transcripts.failed.is_empty(),
        "the transcript import skipped files: {:?}",
        transcripts.failed
    );
    let state = pa_core::agent_state::import_agent_state(agent_dir, &[], &stopping)
        .context("the agent state import did not run")?;
    anyhow::ensure!(
        state.failed.is_empty(),
        "the agent state import skipped files: {:?}",
        state.failed
    );
    if cache == CacheMode::Warm {
        super::warm_sidecars(&manifest.paths.sessions_dir, &manifest.paths.archive_dir)?;
    }
    println!(
        "agent.db: {} transcript(s) imported ({} bytes), {} state file(s) imported",
        transcripts.imported, transcripts.bytes, state.imported
    );
    Ok(())
}

/// The database's file name in the agent dir.
fn database_file() -> &'static str {
    pa_core::session::store::DATABASE_FILE
}

/// The listed files that are read-only now.
fn read_only(files: &[String]) -> anyhow::Result<Vec<PathBuf>> {
    let mut frozen = Vec::new();
    for file in files {
        let path = PathBuf::from(file);
        if std::fs::metadata(&path)
            .with_context(|| format!("stat {}", path.display()))?
            .permissions()
            .readonly()
        {
            frozen.push(path);
        }
    }
    Ok(frozen)
}
