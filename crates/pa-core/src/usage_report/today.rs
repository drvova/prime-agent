//! Today's spend across every session under a sessions root, for `costLimits.perDay`
//! (`session_engine::cost_limits`): the `/usage` page's own `today` total, read once per local day
//! and root on the blocking pool, plus what this process's sessions billed since that read began.
//!
//! A model request asks for the total before it starts, so the read never waits on the scan: until
//! the day's scan lands the total is what this process billed since it began, and a call billed
//! while the scan reads its file may count twice (an over-count, never a missed call of this
//! process).

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

use super::history::{date_key, spend_history};

/// One sessions root's day.
#[derive(Debug, Default)]
struct DayLedger {
    /// The local date (`YYYY-MM-DD`) the ledger counts.
    date: String,
    /// The scanned total of the day's session files; `None` until the scan lands.
    scanned: Option<f64>,
    /// What this process billed since the day's scan began.
    since_scan: f64,
    /// The day's scan has begun.
    scan_started: bool,
}

fn ledgers() -> &'static Mutex<HashMap<PathBuf, DayLedger>> {
    static LEDGERS: OnceLock<Mutex<HashMap<PathBuf, DayLedger>>> = OnceLock::new();
    LEDGERS.get_or_init(Default::default)
}

fn lock() -> std::sync::MutexGuard<'static, HashMap<PathBuf, DayLedger>> {
    ledgers()
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// The ledger of `root` for `date`, started over when the local day turned.
fn ledger_for<'a>(
    ledgers: &'a mut HashMap<PathBuf, DayLedger>,
    root: &Path,
    date: &str,
) -> &'a mut DayLedger {
    let ledger = ledgers.entry(root.to_path_buf()).or_default();
    if ledger.date != date {
        *ledger = DayLedger {
            date: date.to_string(),
            ..DayLedger::default()
        };
    }
    ledger
}

/// Count `cost` (USD) a session under `root` billed just now.
pub(crate) fn record_spend(root: &Path, cost: f64) {
    let date = date_key(super::now_ms());
    ledger_for(&mut lock(), root, &date).since_scan += cost;
}

/// Today's spend (USD) of every session under `root`. The first read of a day starts the day's
/// scan: on the blocking pool inside a runtime (the read answers at once with what it has), inline
/// outside one.
pub(crate) fn spent_today(root: &Path) -> f64 {
    let now = super::now_ms();
    let date = date_key(now);
    let start_scan = {
        let mut ledgers = lock();
        let ledger = ledger_for(&mut ledgers, root, &date);
        let start = !ledger.scan_started;
        if start {
            // The scan reads what the session files hold from here on.
            ledger.scan_started = true;
            ledger.since_scan = 0.0;
        }
        start
    };
    if start_scan {
        let root = root.to_path_buf();
        let scan = move || {
            let scanned = spend_history(&root, now).today.cost;
            let mut ledgers = lock();
            if let Some(ledger) = ledgers.get_mut(&root).filter(|ledger| ledger.date == date) {
                ledger.scanned = Some(scanned);
            }
        };
        match tokio::runtime::Handle::try_current() {
            Ok(runtime) => drop(runtime.spawn_blocking(scan)),
            Err(_) => scan(),
        }
    }
    let ledgers = lock();
    ledgers.get(root).map_or(0.0, |ledger| {
        ledger.scanned.unwrap_or(0.0) + ledger.since_scan
    })
}
