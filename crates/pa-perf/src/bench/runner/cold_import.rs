//! The cold-import pair: one launch on the cold corpus restored without its
//! agent database ([`super::DbState::NotImported`]), so the daemon the TUI
//! spawns runs the whole boot import (`pa_core::session::boot_import`) in
//! the background, as on an agent dir's first boot. `cold-import` is exec ->
//! the import's end; `cold-import-ready` is exec -> the attach pill of the
//! same launch, while the import runs.
//!
//! The import's end is observed on the files themselves: the import makes
//! each original read-only once its copy into the database commits, so the
//! import is done once every file the corpus's own pre-import moved
//! ([`crate::corpus::AgentDb::imported`]) is read-only again. A watcher
//! thread stamps that moment from exec on, whatever the order of the import
//! and the attach.

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use anyhow::Context;

use super::{
    millis, run_socket, stop_daemon, Launch, Mark, Measured, RunCtx, Scenario, FIRST_PAINT_NEEDLE,
};

/// How often the watcher re-reads the files still writable (the import
/// mark's resolution).
const WATCH_POLL: Duration = Duration::from_millis(5);

/// One cold-import launch's two samples.
pub(super) struct ColdImport {
    /// exec -> every imported file read-only (its longest no-output gap
    /// spans the launch through the import's end).
    pub(super) import: Measured,
    /// exec -> the attach pill during the import (with the first paint).
    pub(super) ready: Measured,
}

/// The cold-import launch: the TUI spawns its own daemon (no pre-started
/// one, as cold-start), the first paint and the pill are waited on the pty,
/// then the import's end on the watcher; the daemon stops by protocol.
pub(super) fn launch(ctx: &RunCtx, run: usize) -> anyhow::Result<ColdImport> {
    let socket = run_socket(ctx, run);
    std::fs::create_dir_all(socket.parent().expect("a socket dir"))?;
    let pending: Vec<PathBuf> = ctx.agent_db.imported.clone();
    for file in &pending {
        anyhow::ensure!(
            !std::fs::metadata(file)?.permissions().readonly(),
            "cold-import starts with {} still read-only (restore it NotImported)",
            file.display()
        );
    }
    let watch = Watch::start(pending);
    let outcome: anyhow::Result<ColdImport> = (|| {
        let dump = ctx
            .corpus_root
            .join("failed-streams")
            .join(format!("cold-import-run{run}.bin"));
        let mut launched = Launch::spawn(ctx, &socket, None, FIRST_PAINT_NEEDLE, dump)?;
        launched.wait_ready()?;
        let ready = launched
            .ready
            .context("the cold-import launch never attached")?;
        // Keep the pty drained while the import runs; the stamp is the
        // watcher's, not this wait's return.
        launched.child.wait_screen(
            "the boot import's end (every imported corpus file read-only)",
            launched.spawned + launched.liveness,
            |_| watch.done.get().is_some(),
        )?;
        let done = *watch.done.get().expect("the wait returned on the stamp");
        let import = Mark {
            ms: millis(done.saturating_duration_since(launched.spawned)),
            gap_ms: millis(launched.child.longest_gap_since(launched.spawned)),
        };
        launched.completed = true;
        launched.child.finish();
        Ok(ColdImport {
            import: Measured::single(import),
            ready: Measured {
                first_paint: Some(launched.first.ms),
                ..Measured::single(ready)
            },
        })
    })();
    drop(watch);
    let stopped = stop_daemon(&socket);
    let pair = outcome.with_context(|| format!("{:?} run {run}", Scenario::ColdImport))?;
    stopped?;
    Ok(pair)
}

/// The watcher thread: stamps the moment no watched file is writable.
struct Watch {
    done: Arc<OnceLock<Instant>>,
    stop: Arc<AtomicBool>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl Watch {
    fn start(mut pending: Vec<PathBuf>) -> Self {
        let done = Arc::new(OnceLock::new());
        let stop = Arc::new(AtomicBool::new(false));
        let thread = {
            let (done, stop) = (Arc::clone(&done), Arc::clone(&stop));
            std::thread::spawn(move || {
                while !stop.load(Ordering::Relaxed) {
                    pending.retain(|file| {
                        !std::fs::metadata(file)
                            .is_ok_and(|metadata| metadata.permissions().readonly())
                    });
                    if pending.is_empty() {
                        let _ = done.set(Instant::now());
                        return;
                    }
                    std::thread::sleep(WATCH_POLL);
                }
            })
        };
        Self {
            done,
            stop,
            thread: Some(thread),
        }
    }
}

impl Drop for Watch {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}
