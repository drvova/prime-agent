//! The daemon goldens: what the daemon answers to a scenario a test pins,
//! committed as `tests/fixtures/daemon_goldens/<test>.json`. They were
//! recorded from the old daemon (the `pa-daemon` supervisor, deleted in
//! phase 10), and its answers stay the reference: the runtime daemon must
//! answer as it did.
//!
//! - **The check.** [`DaemonGolden::check`] masks the runtime daemon's value
//!   and compares it with the golden's, which is committed masked.
//! - **Re-blessing.** With `PA_BLESS_DAEMON_GOLDENS=1` each check records the
//!   runtime daemon's value, masked, into its golden instead of comparing; a
//!   value the check would pass stays as committed (an object's members in
//!   their committed order), and a golden keeps only the keys its test
//!   checked. So a re-bless on code that passes changes nothing, and one
//!   after a deliberate change shows what changed: its diff is reviewed like
//!   code. CI never runs one.
//! - **The masks.** One normaliser, the check's, masks a value both when it
//!   records and when it compares: the test's directory (a bed's, whose name
//!   is random) is `{bed-dir}`, the checkout `{checkout}`, and each other
//!   value that differs from run to run on the same code is masked by its
//!   rule in [`mask`]. [`DaemonGolden::take`] puts the test's own directory
//!   and checkout back, for a test that reads the golden's paths. What a
//!   test already reduces to its form before comparing (ids, times, pids it
//!   writes as `<n>` or `<time>`) is the test's own.
//! - **The keys.** A golden holds one value per key: the daemon's answers,
//!   and what the test read of the files the daemon left (its transcript
//!   rows, its settings).
//!
//! `compaction-live-ts.json` beside them is different: a capture of the
//! TypeScript daemon's wire, read whole by `queue_edit`, never re-blessed.

use std::cell::RefCell;
use std::path::{Path, PathBuf};

use serde::de::DeserializeOwned;
use serde::Serialize;
use serde_json::{Map, Value};

use super::Bed;

/// The variable that records the runtime daemon's answers into the goldens.
const BLESS_ENV: &str = "PA_BLESS_DAEMON_GOLDENS";

/// One test's golden.
pub(super) struct DaemonGolden {
    path: PathBuf,
    /// Each run's own path and the placeholder a golden names it by, the
    /// longer first (the bed may lie under the checkout).
    paths: [(String, &'static str); 2],
    /// The golden as committed: masked.
    values: Map<String, Value>,
    /// While re-blessing, the values the test's checks recorded.
    blessed: Option<RefCell<Map<String, Value>>>,
}

impl DaemonGolden {
    /// The golden `name`, its paths read as `bed`'s.
    pub(super) fn open(name: &str, bed: &Bed) -> Self {
        let manifest = Path::new(env!("CARGO_MANIFEST_DIR"));
        let checkout = manifest
            .parent()
            .and_then(Path::parent)
            .expect("the checkout");
        let mut paths = [
            (bed.dir.path().display().to_string(), "{bed-dir}"),
            (checkout.display().to_string(), "{checkout}"),
        ];
        paths.sort_by_key(|(real, _)| std::cmp::Reverse(real.len()));
        let path = manifest
            .join("tests/fixtures/daemon_goldens")
            .join(format!("{name}.json"));
        let blessed = std::env::var_os(BLESS_ENV).map(|_| RefCell::new(Map::new()));
        let values = match std::fs::read_to_string(&path) {
            Ok(text) => serde_json::from_str(&text).expect("a golden object"),
            Err(error) if blessed.is_some() && error.kind() == std::io::ErrorKind::NotFound => {
                Map::new()
            }
            Err(error) => panic!(
                "the daemon golden {}: {error} (record it with {BLESS_ENV}=1)",
                path.display()
            ),
        };
        DaemonGolden {
            path,
            paths,
            values,
            blessed,
        }
    }

    /// The golden's `key`, its paths read as the bed's; the values [`mask`]
    /// masks stay masked.
    pub(super) fn take<T: DeserializeOwned>(&self, key: &str) -> T {
        let value = self
            .values
            .get(key)
            .unwrap_or_else(|| panic!("{} holds no {key}", self.path.display()));
        let mut text = value.to_string();
        for (real, placeholder) in &self.paths {
            text = text.replace(placeholder, real);
        }
        serde_json::from_str(&text)
            .unwrap_or_else(|error| panic!("{}'s {key}: {error}", self.path.display()))
    }

    /// Whether the runtime daemon's `runtime` is the golden's `key`, both
    /// masked; while re-blessing, `runtime` is recorded as the golden's
    /// `key` instead.
    pub(super) fn check<T: Serialize>(&self, key: &str, runtime: &T) {
        let mut text = serde_json::to_value(runtime)
            .expect("a serializable value")
            .to_string();
        for (real, placeholder) in &self.paths {
            text = text.replace(real, placeholder);
        }
        let mut runtime: Value = serde_json::from_str(&text).expect("a masked value");
        mask(&mut runtime);
        let Some(blessed) = &self.blessed else {
            let golden = self
                .values
                .get(key)
                .unwrap_or_else(|| panic!("{} holds no {key}", self.path.display()));
            assert_eq!(
                &runtime,
                golden,
                "the runtime daemon's {key} (left) is not {}'s (right)",
                self.path.display()
            );
            return;
        };
        // A value the check would pass (an object's members in any order)
        // stays as committed, so a re-bless diff shows only what changed.
        let recorded = match self.values.get(key) {
            Some(committed) if *committed == runtime => committed.clone(),
            _ => runtime,
        };
        let mut blessed = blessed.borrow_mut();
        blessed.insert(key.to_string(), recorded);
        // The committed keys keep their order; a new one follows them.
        let mut written: Map<String, Value> = self
            .values
            .keys()
            .filter_map(|key| Some((key.clone(), blessed.get(key)?.clone())))
            .collect();
        for (key, value) in blessed.iter() {
            if !written.contains_key(key) {
                written.insert(key.clone(), value.clone());
            }
        }
        let mut text = serde_json::to_string_pretty(&Value::Object(written)).unwrap();
        text.push('\n');
        std::fs::write(&self.path, text)
            .unwrap_or_else(|error| panic!("{}: {error}", self.path.display()));
    }
}

/// Masks, in place, each value in `value` that differs from run to run on
/// the same code, for both sides of a [`DaemonGolden::check`]. Each rule
/// says why its value is the run's, never the code's.
fn mask(value: &mut Value) {
    match value {
        Value::Object(object) => {
            for (key, member) in object.iter_mut() {
                // The `/usage` spend page's `daily` rows: its window is the
                // 30 days ending on the run's own day. The days must be in
                // order; each becomes its place in the window, so every
                // row's totals are still compared one for one.
                if let ("daily", Value::Array(days)) = (key.as_str(), &mut *member) {
                    let dates: Vec<&str> =
                        days.iter().filter_map(|day| day["date"].as_str()).collect();
                    assert!(
                        dates.len() == days.len() && dates.windows(2).all(|pair| pair[0] < pair[1]),
                        "the spend page's window is its days in order: {dates:?}"
                    );
                    for (place, day) in days.iter_mut().enumerate() {
                        day["date"] = Value::String(format!("{{day {place}}}"));
                    }
                }
                mask(member);
            }
        }
        Value::Array(items) => items.iter_mut().for_each(mask),
        Value::Null | Value::Bool(_) | Value::Number(_) | Value::String(_) => {}
    }
}
