//! API key rotation: a provider's key pool (its key variable's pool variable, e.g.
//! `OPENAI_API_KEYS`, see [`crate::env_api_keys::get_env_api_key_pool`]) is served round-robin
//! among the keys not cooling down. A key a provider throttled (429, or an overload with a
//! requested wait) cools until the provider's reset, shared by every request in the process; a
//! key the provider rejected (401/403) is skipped for the process's life. Key values never leave
//! the request: the ring keys its state by the key's short hash and reports a key by its index.

use std::collections::HashMap;
use std::sync::{Mutex, OnceLock};

use pa_types::control::LimitReport;

use super::key_hash;
use crate::types::StreamOptions;

/// The cooldown of a throttled key whose response named no reset.
const DEFAULT_COOLDOWN_MS: u64 = 10_000;

/// One request's key pool: the request's own key is one of the pool's keys, so the gate may
/// send it with any of them.
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct Rotation {
    pub(crate) provider: String,
    pub(crate) keys: Vec<String>,
    /// The index of the key the request resolved to (what it sends when every key is bad).
    pub(crate) original: usize,
}

impl std::fmt::Debug for Rotation {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("Rotation")
            .field("provider", &self.provider)
            .field("keys", &self.keys.len())
            .field("original", &self.original)
            .finish()
    }
}

impl Rotation {
    /// The rotation a request to `provider` takes from `pool`: `None` unless the pool holds two
    /// or more keys and the request's own key is one of them. A request pinned to its own
    /// credential (a named credential, a session created with its own key, `--api-key`) carries
    /// a key outside the pool or an admission identity, and is sent with its key alone.
    pub(crate) fn for_request(
        provider: &str,
        pool: Vec<String>,
        options: Option<&StreamOptions>,
    ) -> Option<Self> {
        let options = options.filter(|options| options.admission_credential.is_none())?;
        let key = options.api_key.as_deref()?;
        let original = pool.iter().position(|pooled| pooled == key)?;
        (pool.len() >= 2).then(|| Self {
            provider: provider.to_string(),
            keys: pool,
            original,
        })
    }
}

/// The key a request is sent with next.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Pick {
    /// This key is available now.
    Key(usize),
    /// Every usable key is cooling; this one is free first, at `until_ms`.
    Wait { index: usize, until_ms: u64 },
    /// The provider rejected every key.
    Exhausted,
}

#[derive(Debug, Clone, Copy, Default)]
struct KeyState {
    cooling_until_ms: u64,
    bad: bool,
}

#[derive(Default)]
struct ProviderKeys {
    cursor: usize,
    keys: HashMap<String, KeyState>,
}

/// The process's key state per provider.
#[derive(Default)]
pub(crate) struct KeyRing {
    providers: Mutex<HashMap<String, ProviderKeys>>,
}

impl KeyRing {
    fn with<T>(&self, provider: &str, apply: impl FnOnce(&mut ProviderKeys) -> T) -> T {
        let mut providers = self
            .providers
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        apply(providers.entry(provider.to_string()).or_default())
    }

    /// The next key round-robin among the keys neither bad nor cooling at `now_ms`.
    pub(crate) fn pick(&self, rotation: &Rotation, now_ms: u64) -> Pick {
        let hashes: Vec<String> = rotation.keys.iter().map(|key| key_hash(key)).collect();
        self.with(&rotation.provider, |state| {
            let count = hashes.len();
            let mut soonest: Option<(usize, u64)> = None;
            for offset in 0..count {
                let index = (state.cursor + offset) % count;
                let key = state.keys.get(&hashes[index]).copied().unwrap_or_default();
                if key.bad {
                    continue;
                }
                if key.cooling_until_ms <= now_ms {
                    state.cursor = index + 1;
                    return Pick::Key(index);
                }
                if soonest.is_none_or(|(_, until)| key.cooling_until_ms < until) {
                    soonest = Some((index, key.cooling_until_ms));
                }
            }
            soonest.map_or(Pick::Exhausted, |(index, until_ms)| Pick::Wait {
                index,
                until_ms,
            })
        })
    }

    /// Cool key `index` until `until_ms` (a later cooldown already set stands).
    pub(crate) fn cool(&self, rotation: &Rotation, index: usize, until_ms: u64) {
        let hash = key_hash(&rotation.keys[index]);
        self.with(&rotation.provider, |state| {
            let key = state.keys.entry(hash).or_default();
            key.cooling_until_ms = key.cooling_until_ms.max(until_ms);
        });
    }

    /// Skip key `index` for the process's life; `true` the first time.
    pub(crate) fn mark_bad(&self, rotation: &Rotation, index: usize) -> bool {
        let hash = key_hash(&rotation.keys[index]);
        self.with(&rotation.provider, |state| {
            let key = state.keys.entry(hash).or_default();
            !std::mem::replace(&mut key.bad, true)
        })
    }
}

/// The process's key ring.
pub(crate) fn ring() -> &'static KeyRing {
    static RING: OnceLock<KeyRing> = OnceLock::new();
    RING.get_or_init(KeyRing::default)
}

/// How long a throttled key cools: the provider's requested wait, else the reset of a window it
/// reported exhausted, else [`DEFAULT_COOLDOWN_MS`]. Unlike the admission controller's pacing
/// cap, a long quota reset is kept whole: the pool's other keys serve meanwhile.
pub(crate) fn cooldown_ms(limits: &LimitReport) -> u64 {
    let exhausted = [limits.requests, limits.tokens]
        .into_iter()
        .filter(|window| window.remaining == Some(0))
        .filter_map(|window| window.reset_ms)
        .max();
    limits
        .retry_after_ms
        .or(exhausted)
        .unwrap_or(DEFAULT_COOLDOWN_MS)
}
