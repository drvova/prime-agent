//! Configured per-provider concurrency caps (`providerLimits.<provider>.maxConcurrent`): a hard
//! ceiling on one provider's requests in flight across the process, above the adaptive
//! per-key controller. Waiters are served first come, first served (tokio's fair semaphore); a
//! waiter whose request is aborted leaves the queue, and a held slot returns when its request
//! settles.

use std::collections::HashMap;
use std::sync::{Arc, OnceLock, RwLock};

use tokio::sync::Semaphore;

/// Each capped provider's cap and its slots.
type Caps = HashMap<String, (u32, Arc<Semaphore>)>;

fn caps() -> &'static RwLock<Caps> {
    static CAPS: OnceLock<RwLock<Caps>> = OnceLock::new();
    CAPS.get_or_init(|| RwLock::new(HashMap::new()))
}

/// Replace the process's provider caps with `limits` (provider id, most requests in flight; a
/// zero is no cap). A provider whose cap is unchanged keeps its slots and queue; a changed cap
/// starts a fresh one, and requests holding the old cap's slots finish against it.
pub fn set_provider_limits(limits: impl IntoIterator<Item = (String, u32)>) {
    let mut caps = caps()
        .write()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let mut next = HashMap::new();
    for (provider, max) in limits.into_iter().filter(|(_, max)| *max > 0) {
        let cap = match caps.remove(&provider) {
            Some((kept, semaphore)) if kept == max => (kept, semaphore),
            Some(_) | None => (max, Arc::new(Semaphore::new(max as usize))),
        };
        next.insert(provider, cap);
    }
    *caps = next;
}

/// `provider`'s cap, when one is configured.
pub(crate) fn cap(provider: &str) -> Option<Arc<Semaphore>> {
    caps()
        .read()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .get(provider)
        .map(|(_, semaphore)| Arc::clone(semaphore))
}
