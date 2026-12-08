//! Gemini explicit context caching (the Gemini API's v1beta `cachedContents`): the request's
//! static prefix (`systemInstruction`, `tools`, `toolConfig`) goes into one cache entry per hosted
//! session lifetime, and each request names that entry (`cachedContent`) instead of sending the
//! prefix again.
//!
//! What Google's reference states is followed as stated: create is `POST {root}/cachedContents`
//! with `model: "models/{id}"`, a `ttl` like `"300s"` and the prefix fields; a request names the
//! entry's `name`; `PATCH {root}/{name}` with `{"ttl": ...}` extends it; `DELETE {root}/{name}`
//! removes it; explicit caching is for Gemini 3 and 2.5, not Gemini 4. What it leaves unstated is
//! handled so that no turn ever fails because of the cache:
//!
//! - the minimum prefix size for an explicit cache: below the implicit-caching minima (2,048
//!   tokens on 2.5, 4,096 on 3, estimated at four bytes a token) no entry is made;
//! - whether a request may send the prefix fields beside `cachedContent`: it never does;
//! - the error for an expired, deleted or mismatched entry: a request that named one and is
//!   refused with 400, 403 or 404 is sent once more uncached, and that prefix is not cached again
//!   in the session's lifetime;
//! - a create that fails for any reason (or takes longer than [`CREATE_TIMEOUT`]) sends the
//!   request uncached and is not retried for that prefix in the session's lifetime;
//! - a Vertex path, and what a proxy or a `baseUrl` override does with `cachedContents`: only the
//!   documented API root ([`GEMINI_API_ROOT`]) is cached.
//!
//! The state lives in the hosted session's scope ([`pa_types::session_scope`]), one per lifetime,
//! and the lifetime's end deletes its entry from a thread of its own (fire-and-forget: nothing
//! waits for the reply). A print run's sessions are hosted; an embedding that runs its one
//! session without hosting it (the RPC mode) names that session's lifetime with
//! [`set_unhosted_lifetime`] and ends it as the session ends. Any other request outside a hosted
//! session is never cached, so no entry outlives a session the provider cannot see end. A process
//! that exits right after its lifetimes end waits for their deletes with
//! [`wait_for_pending_deletes`] once its output is written.

use std::collections::HashSet;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, LazyLock, Mutex, PoisonError};
use std::time::{Duration, Instant};

use pa_types::session_scope::SessionScope;
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};

use crate::types::{CacheRetention, Model, StreamOptions};
use crate::utils_inner::http::{send, RequestOptions};
use crate::utils_inner::stream_failure::{ConnectionErrorProfile, ProviderError};

/// The Gemini API root the generate URL uses when the model names no other base URL, and the
/// only root whose `cachedContents` Google documents.
pub(crate) const GEMINI_API_ROOT: &str = "https://generativelanguage.googleapis.com/v1beta";

/// The entry's lifetime for the `short` retention (the providers' five-minute class).
const SHORT_TTL: Duration = Duration::from_secs(300);
/// The entry's lifetime for the `long` retention (the providers' one-hour class).
const LONG_TTL: Duration = Duration::from_secs(3600);
/// The longest a create may take before the request goes out uncached.
const CREATE_TIMEOUT: Duration = Duration::from_secs(30);
/// The longest an extension may take before the entry is given up and made again.
const PATCH_TIMEOUT: Duration = Duration::from_secs(15);
/// The longest a detached delete waits for its reply.
const DELETE_TIMEOUT_MS: u64 = 10_000;
/// An entry with less than this left is treated as already gone.
const EXPIRY_MARGIN: Duration = Duration::from_secs(15);
/// Prefix bytes per estimated token (a JSON prefix runs at three to four bytes a token, so the
/// estimate errs toward skipping a prefix near the floor).
const BYTES_PER_TOKEN: usize = 4;

static CREATED: AtomicU64 = AtomicU64::new(0);
static HITS: AtomicU64 = AtomicU64::new(0);
static FALLBACKS: AtomicU64 = AtomicU64::new(0);

/// Gemini explicit cache counts since the last take (process-wide).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct GeminiCacheStats {
    /// Cache entries created.
    pub created_count: u64,
    /// Requests sent naming a cache entry.
    pub hit_count: u64,
    /// Requests that went out uncached because a create failed or a request that named an entry
    /// was refused.
    pub fallback_count: u64,
}

/// The lifetime requests outside a hosted session cache under, when the embedding set one.
static UNHOSTED: Mutex<Option<Arc<SessionScope>>> = Mutex::new(None);

/// How many entry deletes are started and not yet answered or given up.
static PENDING_DELETES: Mutex<usize> = Mutex::new(0);
/// Signalled each time a delete settles.
static DELETE_SETTLED: Condvar = Condvar::new();

/// Cache the requests made on a thread with no session scope under `lifetime`: for an embedding
/// that runs one session at a time without hosting it (the RPC mode). The scope is never entered;
/// it carries the session's entry, and its end ([`SessionScope::end`], which the embedding calls
/// when the session ends or is replaced) deletes the entry. A later call replaces it; an ended
/// lifetime caches nothing.
pub fn set_unhosted_lifetime(lifetime: Arc<SessionScope>) {
    *UNHOSTED.lock().unwrap_or_else(PoisonError::into_inner) = Some(lifetime);
}

/// Wait until every entry delete started so far has its reply or has given up, for at most the
/// delete's own timeout (10 s). Blocking. A process calls this as it exits, after its lifetimes
/// ended and its output is written, so the exit does not cut a delete off (an exit that skips it,
/// an interrupt, leaves the entry to its TTL).
pub fn wait_for_pending_deletes() {
    let deadline = Instant::now() + Duration::from_millis(DELETE_TIMEOUT_MS);
    let mut pending = PENDING_DELETES
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    while *pending > 0 {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return;
        }
        pending = DELETE_SETTLED
            .wait_timeout(pending, left)
            .unwrap_or_else(PoisonError::into_inner)
            .0;
    }
}

/// One started delete, counted in [`PENDING_DELETES`] until it drops.
struct PendingDelete;

impl PendingDelete {
    fn start() -> Self {
        *PENDING_DELETES
            .lock()
            .unwrap_or_else(PoisonError::into_inner) += 1;
        Self
    }
}

impl Drop for PendingDelete {
    fn drop(&mut self) {
        let mut pending = PENDING_DELETES
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        *pending = pending.saturating_sub(1);
        DELETE_SETTLED.notify_all();
    }
}

/// Take (and reset) the counts since the last take.
#[must_use]
pub fn take_stats() -> GeminiCacheStats {
    GeminiCacheStats {
        created_count: CREATED.swap(0, Ordering::Relaxed),
        hit_count: HITS.swap(0, Ordering::Relaxed),
        fallback_count: FALLBACKS.swap(0, Ordering::Relaxed),
    }
}

/// The prefix fields a cache entry holds and a cached request leaves out.
const PREFIX_FIELDS: [&str; 3] = ["systemInstruction", "tools", "toolConfig"];

/// A request that names a cache entry: the body to send, and what undoes it if the API refuses
/// the entry.
pub(crate) struct CachedRequest {
    pub(crate) body: Value,
    key: String,
    state: Arc<SessionCaches>,
}

impl CachedRequest {
    /// Whether a refusal of a request that named an entry may be the entry's fault (expired,
    /// deleted, or bound to another model; Google does not document the error).
    pub(crate) fn may_be_refused_for(status: u16) -> bool {
        matches!(status, 400 | 403 | 404)
    }

    /// The API refused the request that named the entry: the entry is dropped (and deleted),
    /// the prefix is not cached again in this lifetime, and the caller sends the request
    /// uncached.
    pub(crate) fn abandon(self) {
        FALLBACKS.fetch_add(1, Ordering::Relaxed);
        let dropped = {
            let mut inner = self.state.lock();
            inner.failed.insert(self.key.clone());
            if inner
                .entry
                .as_ref()
                .is_some_and(|entry| entry.key == self.key)
            {
                inner.entry.take()
            } else {
                None
            }
        };
        if let Some(entry) = dropped {
            entry.delete_detached();
        }
    }
}

/// One lifetime's cache: the entry in use, and the prefixes whose create or use failed.
#[derive(Default)]
struct SessionCaches {
    inner: Mutex<CachesInner>,
}

#[derive(Default)]
struct CachesInner {
    entry: Option<CacheEntry>,
    failed: HashSet<String>,
    /// Whether the lifetime's end deletes the entry (registered with the first entry).
    release_armed: bool,
}

impl SessionCaches {
    fn lock(&self) -> std::sync::MutexGuard<'_, CachesInner> {
        self.inner.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

/// A live cache entry and what deleting it needs. The headers carry the request's credential in
/// memory only; the key is a digest that never holds it.
struct CacheEntry {
    key: String,
    name: String,
    expires_at: Instant,
    ttl: Duration,
    root: String,
    headers: Vec<(String, String)>,
}

impl CacheEntry {
    /// Delete the entry from a thread of its own, in the calling session's scope; nothing waits
    /// for it, and a failed delete leaves the entry to its TTL.
    fn delete_detached(self) {
        // Settled when the thread's body ends, or with it when the thread does not start.
        let pending = PendingDelete::start();
        let body = pa_types::session_scope::propagate(move || {
            let _pending = pending;
            let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            else {
                return;
            };
            let mut headers = self.headers;
            // The thread's runtime ends with the delete: its connection is not pooled.
            headers.push(("connection".into(), "close".into()));
            let deleted = runtime.block_on(send(RequestOptions {
                headers,
                timeout_ms: Some(DELETE_TIMEOUT_MS),
                connection: ConnectionErrorProfile::RawFetch,
                ..RequestOptions::new(
                    reqwest::Method::DELETE,
                    format!("{}/{}", self.root, self.name),
                )
            }));
            if let Err(error) = deleted {
                tracing::debug!("gemini cache entry delete failed: {error:?}");
            }
        });
        if let Err(error) = std::thread::Builder::new()
            .name("gemini-cache-delete".into())
            .spawn(body)
        {
            tracing::debug!("gemini cache entry delete not started: {error}");
        }
    }
}

/// The documented API roots, plus the loopback servers the tests register for themselves.
fn is_documented_root(root: &str) -> bool {
    root == GEMINI_API_ROOT || test_roots::contains(root)
}

/// The smallest estimated prefix (in tokens) worth an entry on `model_id`, or `None` when the
/// model has no documented explicit caching (Gemini 4, any other generation, an id without one).
fn minimum_prefix_tokens(model_id: &str) -> Option<usize> {
    static GENERATION: LazyLock<regex::Regex> = LazyLock::new(|| {
        regex::Regex::new(r"^gemini-(2\.5|3(?:\.\d+)?)(?:-|$)").expect("static regex")
    });
    let id = model_id.to_ascii_lowercase();
    let generation = GENERATION.captures(&id)?;
    if &generation[1] == "2.5" {
        Some(2_048)
    } else {
        Some(4_096)
    }
}

/// Decide whether `params` (the generate body, after the payload hook) goes out naming a cache
/// entry, creating or extending the entry as needed. `Ok(None)` sends `params` as it is; only an
/// abort is an error.
#[expect(
    clippy::too_many_lines,
    reason = "the decision reads in the order it runs: eligibility, reuse, extension, create"
)]
pub(crate) async fn prepare(
    model: &Model,
    root: &str,
    headers: &[(String, String)],
    params: &Value,
    options: &StreamOptions,
) -> Result<Option<CachedRequest>, ProviderError> {
    let unhosted = || {
        UNHOSTED
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
            .filter(|lifetime| !lifetime.has_ended())
    };
    let Some(scope) = pa_types::session_scope::current().or_else(unhosted) else {
        return Ok(None);
    };
    if options.explicit_cache == Some(false) {
        return Ok(None);
    }
    let ttl = match crate::providers::anthropic::resolve_cache_retention(options.cache_retention) {
        CacheRetention::None => return Ok(None),
        CacheRetention::Short => SHORT_TTL,
        CacheRetention::Long => LONG_TTL,
    };
    let Some(floor) = minimum_prefix_tokens(&model.id) else {
        return Ok(None);
    };
    if !is_documented_root(root) {
        return Ok(None);
    }
    let Some(body) = params.as_object() else {
        return Ok(None);
    };
    let prefix: Map<String, Value> = PREFIX_FIELDS
        .iter()
        .filter_map(|field| Some(((*field).to_string(), body.get(*field)?.clone())))
        .collect();
    let prefix_text = Value::Object(prefix.clone()).to_string();
    if prefix.is_empty() || prefix_text.len() / BYTES_PER_TOKEN < floor {
        return Ok(None);
    }
    let key = cache_key(&model.id, root, &prefix_text, headers);
    let state = scope.slot_or_insert_with(SessionCaches::default);

    // The entry in use: kept while its prefix is unchanged, extended once half its lifetime has
    // passed, replaced when the prefix changed or it has run out.
    let current = {
        let mut inner = state.lock();
        if inner.failed.contains(&key) {
            return Ok(None);
        }
        let now = Instant::now();
        match inner.entry.take() {
            Some(entry) if entry.key == key && entry.expires_at > now + EXPIRY_MARGIN => {
                if entry.expires_at.saturating_duration_since(now) > entry.ttl / 2 {
                    let name = entry.name.clone();
                    inner.entry = Some(entry);
                    return Ok(Some(naming(body, &name, &key, &state)));
                }
                Some(entry)
            }
            Some(entry) if entry.key == key => None,
            Some(other_prefix) => {
                drop(inner);
                other_prefix.delete_detached();
                None
            }
            None => None,
        }
    };
    if let Some(mut entry) = current {
        entry.ttl = ttl;
        let started = Instant::now();
        let patched = with_deadline(
            PATCH_TIMEOUT,
            options,
            send_json(
                reqwest::Method::PATCH,
                format!("{root}/{}", entry.name),
                headers,
                &json!({ "ttl": ttl_text(ttl) }),
                options,
            ),
        )
        .await?;
        if patched.is_some() {
            entry.expires_at = started + ttl;
            let name = entry.name.clone();
            store(&scope, &state, entry);
            return Ok(Some(naming(body, &name, &key, &state)));
        }
        // Not extended: the entry is given up and a new one made.
        entry.delete_detached();
    }

    let mut create = prefix;
    create.insert("model".into(), json!(format!("models/{}", model.id)));
    create.insert("ttl".into(), json!(ttl_text(ttl)));
    let started = Instant::now();
    let created = with_deadline(
        CREATE_TIMEOUT,
        options,
        send_json(
            reqwest::Method::POST,
            format!("{root}/cachedContents"),
            headers,
            &Value::Object(create),
            options,
        ),
    )
    .await?;
    let name = created
        .as_ref()
        .and_then(|reply| reply["name"].as_str())
        .filter(|name| name.starts_with("cachedContents/"))
        .map(str::to_string);
    let Some(name) = name else {
        FALLBACKS.fetch_add(1, Ordering::Relaxed);
        state.lock().failed.insert(key);
        return Ok(None);
    };
    CREATED.fetch_add(1, Ordering::Relaxed);
    store(
        &scope,
        &state,
        CacheEntry {
            key: key.clone(),
            name: name.clone(),
            expires_at: started + ttl,
            ttl,
            root: root.to_string(),
            headers: headers.to_vec(),
        },
    );
    Ok(Some(naming(body, &name, &key, &state)))
}

/// The generate body without its prefix fields, naming the entry `name`.
fn naming(
    body: &Map<String, Value>,
    name: &str,
    key: &str,
    state: &Arc<SessionCaches>,
) -> CachedRequest {
    HITS.fetch_add(1, Ordering::Relaxed);
    let mut cached: Map<String, Value> = body
        .iter()
        .filter(|(field, _)| !PREFIX_FIELDS.contains(&field.as_str()))
        .map(|(field, value)| (field.clone(), value.clone()))
        .collect();
    cached.insert("cachedContent".into(), json!(name));
    CachedRequest {
        body: Value::Object(cached),
        key: key.to_string(),
        state: Arc::clone(state),
    }
}

/// Keep `entry` as the lifetime's entry (deleting one a concurrent request stored meanwhile), and
/// arm the lifetime's end to delete it. An entry made after the lifetime ended is deleted at once.
fn store(scope: &Arc<SessionScope>, state: &Arc<SessionCaches>, entry: CacheEntry) {
    let (replaced, arm) = {
        let mut inner = state.lock();
        let replaced = inner.entry.replace(entry);
        let arm = !inner.release_armed;
        inner.release_armed = true;
        (replaced, arm)
    };
    if let Some(replaced) = replaced {
        replaced.delete_detached();
    }
    if arm {
        let state = Arc::clone(state);
        scope.at_end(Box::new(move || {
            let entry = state.lock().entry.take();
            if let Some(entry) = entry {
                entry.delete_detached();
            }
        }));
    } else if scope.has_ended() {
        let entry = state.lock().entry.take();
        if let Some(entry) = entry {
            entry.delete_detached();
        }
    }
}

/// The digest an entry is keyed by: the model, the API root, the prefix, and the credential the
/// request authenticates with (hashed; the key itself is never kept in the digest's input).
fn cache_key(
    model_id: &str,
    root: &str,
    prefix_text: &str,
    headers: &[(String, String)],
) -> String {
    let mut credential = Sha256::new();
    for (name, value) in headers {
        if name.eq_ignore_ascii_case("x-goog-api-key") || name.eq_ignore_ascii_case("authorization")
        {
            credential.update(name.to_ascii_lowercase().as_bytes());
            credential.update([0]);
            credential.update(value.as_bytes());
            credential.update([0]);
        }
    }
    let mut digest = Sha256::new();
    for part in [model_id.as_bytes(), root.as_bytes(), prefix_text.as_bytes()] {
        digest.update(part.len().to_le_bytes());
        digest.update(part);
    }
    digest.update(credential.finalize());
    hex::encode(digest.finalize())
}

fn ttl_text(ttl: Duration) -> String {
    format!("{}s", ttl.as_secs())
}

/// Run `request` under `limit` and the request's abort signal: `Ok(None)` when it timed out or
/// failed, an error only for an abort.
async fn with_deadline(
    limit: Duration,
    options: &StreamOptions,
    request: impl std::future::Future<Output = Result<Value, ProviderError>>,
) -> Result<Option<Value>, ProviderError> {
    let outcome = tokio::time::timeout(limit, request).await;
    if options
        .signal
        .as_ref()
        .is_some_and(tokio_util::sync::CancellationToken::is_cancelled)
    {
        return Err(ProviderError::Aborted);
    }
    match outcome {
        Ok(Ok(reply)) => Ok(Some(reply)),
        Ok(Err(ProviderError::Aborted)) => Err(ProviderError::Aborted),
        Ok(Err(error)) => {
            tracing::debug!("gemini cache request failed: {error:?}");
            Ok(None)
        }
        Err(_) => Ok(None),
    }
}

/// One JSON request to the cache API; a non-2xx status or a body that is not JSON is an error.
async fn send_json(
    method: reqwest::Method,
    url: String,
    headers: &[(String, String)],
    body: &Value,
    options: &StreamOptions,
) -> Result<Value, ProviderError> {
    let mut response = send(RequestOptions {
        headers: headers.to_vec(),
        body: Some(body.to_string()),
        signal: options.signal.clone(),
        connection: ConnectionErrorProfile::RawFetch,
        ..RequestOptions::new(method, url)
    })
    .await?;
    let text = response.read_all_text().await?;
    if response.status >= 300 {
        return Err(ProviderError::Message(format!(
            "cache request answered {}",
            response.status
        )));
    }
    // An extension's reply body is not documented: an empty one is a success.
    if text.trim().is_empty() {
        return Ok(Value::Null);
    }
    serde_json::from_str(&text)
        .map_err(|error| ProviderError::Message(format!("cache reply is not JSON: {error}")))
}

/// Loopback API roots a test serves `cachedContents` on (test builds only; empty otherwise).
mod test_roots {
    #[cfg(test)]
    static ROOTS: std::sync::Mutex<Vec<String>> = std::sync::Mutex::new(Vec::new());

    #[cfg(test)]
    pub(crate) fn allow(root: &str) {
        ROOTS
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(root.to_string());
    }

    pub(super) fn contains(root: &str) -> bool {
        #[cfg(test)]
        {
            ROOTS
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .iter()
                .any(|allowed| allowed == root)
        }
        #[cfg(not(test))]
        {
            let _ = root;
            false
        }
    }
}

#[cfg(test)]
mod tests;
