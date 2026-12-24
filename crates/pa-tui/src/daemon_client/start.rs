//! A daemon start running behind the first frame: the composition root hands the start of the
//! daemon a socket names to [`start_behind_first_frame`] and draws the UI at once; every connect to
//! that socket waits for the start to settle ([`started`]), so only the attach waits on it, never a
//! paint.

use std::collections::HashMap;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use tokio::sync::watch;

/// A start's outcome as its connects read it: `None` while it runs, then `Ok` or the start's
/// error text.
type StartOutcome = Option<Result<(), String>>;

/// The start each socket was handed ([`start_behind_first_frame`]).
fn starts() -> &'static Mutex<HashMap<PathBuf, watch::Receiver<StartOutcome>>> {
    static STARTS: std::sync::OnceLock<Mutex<HashMap<PathBuf, watch::Receiver<StartOutcome>>>> =
        std::sync::OnceLock::new();
    STARTS.get_or_init(Mutex::default)
}

/// Run `start` (bringing up the daemon that answers on `socket_path`) on its own task and return
/// at once: the caller paints while it runs. Every [`super::DaemonClient::connect`] to
/// `socket_path` from now on waits for it to settle and fails with its error when it failed. Call
/// it inside a tokio runtime.
pub fn start_behind_first_frame(
    socket_path: &Path,
    start: impl Future<Output = Result<(), String>> + Send + 'static,
) {
    let (settled_tx, settled_rx) = watch::channel::<StartOutcome>(None);
    starts()
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .insert(socket_path.to_path_buf(), settled_rx);
    tokio::spawn(async move {
        let outcome = start.await;
        let _ = settled_tx.send(Some(outcome));
    });
}

/// Whether a start was handed for `socket_path` ([`start_behind_first_frame`]).
pub(super) fn handed_off(socket_path: &Path) -> bool {
    starts()
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .contains_key(socket_path)
}

/// Wait for the start handed for `socket_path`, if any, to settle: `Ok` at once when none was
/// handed or it already succeeded.
///
/// # Errors
/// The start's own error, when it failed (or its task died before settling).
pub(super) async fn started(socket_path: &Path) -> anyhow::Result<()> {
    let receiver = starts()
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .get(socket_path)
        .cloned();
    let Some(mut receiver) = receiver else {
        return Ok(());
    };
    let settled = receiver
        .wait_for(Option::is_some)
        .await
        .map_err(|_| anyhow::anyhow!("the daemon start ended without settling"))?
        .clone();
    match settled {
        Some(Ok(())) | None => Ok(()),
        Some(Err(error)) => Err(anyhow::anyhow!(error)),
    }
}
