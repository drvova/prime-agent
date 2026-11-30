//! Learned context windows: what a provider's "request too long" rejections teach about a
//! model's window, kept across sessions. A model may state no window (a `models.json` model
//! without `contextWindow`, a catalog entry without specs) or state a larger one than its server
//! accepts; either way compaction would wait for the provider's rejection on every long session.
//!
//! Each rejection records a ceiling for its provider and model: the estimated size of the request
//! that was refused (the smallest one kept). A session whose model states no window, or a larger
//! one, runs at that ceiling from then on, so compaction fires before the next rejection. A later
//! request that succeeded with more input tokens than the ceiling shows the estimate was wrong,
//! and clears it. Adapted from Nodecode's learned context budget (`provider.lisp`, MIT), which
//! sets ceilings from rejections and floors from successes.
//!
//! The ceilings live in the agent state store (`agent_state::StateFile::LearnedContextWindows`),
//! one document per agent dir, read once per process and written off the request path.

use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock, PoisonError};

use serde::{Deserialize, Serialize};

use crate::agent_state::StateFile;

/// The file the ceilings were addressed by before the agent state database (it keeps the name).
const LEARNED_WINDOWS_FILENAME: &str = "learned-context-windows.json";

/// The stored document: each `provider/model`'s ceiling in tokens.
#[derive(Debug, Default, Serialize, Deserialize)]
struct Document {
    #[serde(default)]
    ceilings: BTreeMap<String, u64>,
}

/// One agent dir's learned windows, shared by every session of the process.
#[derive(Debug)]
pub(crate) struct LearnedWindows {
    path: PathBuf,
    ceilings: Mutex<BTreeMap<String, u64>>,
}

impl LearnedWindows {
    /// The learned windows of `agent_dir`, read from the store the first time this process asks.
    pub(crate) fn for_agent_dir(agent_dir: &Path) -> Arc<Self> {
        static OPEN: OnceLock<Mutex<HashMap<PathBuf, Arc<LearnedWindows>>>> = OnceLock::new();
        let path = agent_dir.join(LEARNED_WINDOWS_FILENAME);
        let mut open = OPEN
            .get_or_init(Mutex::default)
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        Arc::clone(open.entry(path.clone()).or_insert_with(|| {
            let ceilings = match crate::agent_state::read_document(
                crate::agent_state::process_log(),
                StateFile::LearnedContextWindows,
                &path,
            ) {
                Ok(Some(text)) => match serde_json::from_str::<Document>(&text) {
                    Ok(document) => document.ceilings,
                    Err(error) => {
                        tracing::warn!(
                            "learned context windows unreadable, starting empty: {error}"
                        );
                        BTreeMap::new()
                    }
                },
                Ok(None) => BTreeMap::new(),
                Err(error) => {
                    tracing::warn!("learned context windows unreadable, starting empty: {error}");
                    BTreeMap::new()
                }
            };
            Arc::new(Self {
                path,
                ceilings: Mutex::new(ceilings),
            })
        }))
    }

    /// The window a session on `provider`/`model` should run at given the window it states
    /// (0 when unknown): the learned ceiling when there is one and the model states no window or
    /// a larger one, else `None` (the stated window stands).
    pub(crate) fn corrected_window(&self, provider: &str, model: &str, stated: u64) -> Option<u64> {
        let ceiling = *self.lock().get(&key(provider, model))?;
        (stated == 0 || ceiling < stated).then_some(ceiling)
    }

    /// A request of about `estimated_tokens` was rejected as too long: keep it as the model's
    /// ceiling when it is lower than the one kept. Returns the ceiling now kept when it changed.
    pub(crate) fn record_overflow(
        &self,
        provider: &str,
        model: &str,
        estimated_tokens: u64,
    ) -> Option<u64> {
        if estimated_tokens == 0 {
            return None;
        }
        let mut ceilings = self.lock();
        let ceiling = ceilings.entry(key(provider, model)).or_insert(u64::MAX);
        if estimated_tokens >= *ceiling {
            return None;
        }
        *ceiling = estimated_tokens;
        self.save(&ceilings);
        Some(estimated_tokens)
    }

    /// A request with `input_tokens` of input succeeded: a ceiling at or under that was an
    /// overestimate of the window, so it is dropped. Returns whether one was.
    pub(crate) fn record_success(&self, provider: &str, model: &str, input_tokens: u64) -> bool {
        let mut ceilings = self.lock();
        let key = key(provider, model);
        if ceilings
            .get(&key)
            .is_none_or(|ceiling| input_tokens < *ceiling)
        {
            return false;
        }
        ceilings.remove(&key);
        self.save(&ceilings);
        true
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, BTreeMap<String, u64>> {
        self.ceilings.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Write `ceilings` to the store on a blocking thread, off the request path; a failed write
    /// is logged and the next change writes the whole document again.
    fn save(&self, ceilings: &BTreeMap<String, u64>) {
        let document = Document {
            ceilings: ceilings.clone(),
        };
        let path = self.path.clone();
        let write = move || {
            let written = serde_json::to_string_pretty(&document)
                .map_err(anyhow::Error::from)
                .and_then(|text| {
                    crate::agent_state::write_document(
                        StateFile::LearnedContextWindows,
                        &path,
                        text,
                        crate::settings::storage::AtomicWriteOptions::default(),
                    )
                });
            if let Err(error) = written {
                tracing::warn!("learned context windows not saved: {error:#}");
            }
        };
        match tokio::runtime::Handle::try_current() {
            Ok(runtime) => {
                runtime.spawn_blocking(write);
            }
            Err(_) => write(),
        }
    }
}

fn key(provider: &str, model: &str) -> String {
    format!("{provider}/{model}")
}

#[cfg(test)]
mod tests;
