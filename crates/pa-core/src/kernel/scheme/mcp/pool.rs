//! The daemon's shared stdio MCP servers: sessions in one process that
//! resolve a server to the same configuration and launch (its environment
//! and working directory) hold one running server between them instead of
//! each starting its own.
//!
//! A shared server lives on this pool's own runtime, never on a session's:
//! its reading and writing tasks and its child outlive any one session's
//! runtime, so a session that ends, crashes or is rebuilt takes nothing
//! another session still uses with it. Each session holds it through a
//! [`Hold`]; the server is ended and reaped when the last hold is released.
//! A server that died stays held by no new session: the next session that
//! opens it starts a fresh one.
//!
//! Only the connection is shared. What a server tells its client goes to
//! every holding session, and each keeps what concerns it (a resource update
//! only the sessions subscribed to that resource on it). A resource
//! subscription is sent to the server by its first subscriber and ended by
//! its last. Calls, their cancellation (`notifications/cancelled` names the
//! one request), the call policy, telemetry and the namespaces stay each
//! session's own.
//!
//! An HTTP server, a server the ACP client supplied (its literal secrets
//! belong to that client) and a stdio server whose entry says
//! `"shared": false` are never shared: each session opens its own, on its
//! own runtime, as before.

use std::collections::{BTreeSet, HashMap};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError, Weak};

use serde_json::{json, Value};

use super::catalog;
use super::connection::{Connection, Subscription};
use super::credentials::Settings;
use super::{Failure, FailureKind, OnNotice};

/// The sessions listening to one shared server, by holder.
type Listeners = Arc<Mutex<HashMap<u64, OnNotice>>>;

/// One key's shared server: the one open now, if any, behind the lock an
/// open of it holds, so sessions that open it at once start it once.
type Entry = Arc<tokio::sync::Mutex<Weak<Shared>>>;

/// The process's shared servers.
struct Pool {
    /// What shared servers run on.
    runtime: tokio::runtime::Runtime,
    /// Each key's entry; one no one holds or opens is pruned.
    entries: Mutex<HashMap<String, Entry>>,
    next_holder: AtomicU64,
}

fn pool() -> &'static Pool {
    static POOL: OnceLock<Pool> = OnceLock::new();
    POOL.get_or_init(|| Pool {
        // Shared servers' frames are small and their tasks mostly wait: two
        // threads keep one busy server from delaying another's frames.
        runtime: tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("mcp-shared")
            .enable_all()
            .build()
            .unwrap_or_else(|error| panic!("the shared MCP runtime could not start: {error}")),
        entries: Mutex::default(),
        next_holder: AtomicU64::new(1),
    })
}

/// A server several sessions hold.
struct Shared {
    connection: Connection,
    listeners: Listeners,
    /// Per resource URI, the holders subscribed to it.
    subscribers: Mutex<HashMap<String, BTreeSet<u64>>>,
}

impl Shared {
    fn subscribers(&self) -> MutexGuard<'_, HashMap<String, BTreeSet<u64>>> {
        self.subscribers
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
    }
}

/// One session's hold on a shared server. Dropped, it stops hearing the
/// server; the last hold dropped ends the server (killing it when not
/// released with [`Held::close`]).
pub(super) struct Hold {
    holder: u64,
    shared: Arc<Shared>,
}

impl Drop for Hold {
    fn drop(&mut self) {
        self.shared
            .listeners
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(&self.holder);
        self.shared.subscribers().retain(|_, holders| {
            holders.remove(&self.holder);
            !holders.is_empty()
        });
    }
}

/// Ends a task on the pool's runtime when the work that waits for it is
/// dropped (its cell stopped, its session shut down).
struct AbortOnDrop(tokio::task::AbortHandle);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

/// Whether an open started a server or joined one already running.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Opened {
    Started,
    /// Another session's running server was joined.
    Joined,
}

/// A session's connection to one server: its own, or its hold on a shared
/// one.
pub(super) enum Held {
    Own(Box<Connection>),
    Shared(Hold),
}

impl std::ops::Deref for Held {
    type Target = Connection;

    fn deref(&self) -> &Connection {
        match self {
            Held::Own(connection) => connection,
            Held::Shared(hold) => &hold.shared.connection,
        }
    }
}

impl Held {
    /// Open `server` as `settings` resolve it: join or start the shared
    /// server of the same configuration and launch, or open the session's
    /// own connection to a server that is never shared. `on_notice` hears
    /// the server's notifications for this session.
    ///
    /// # Errors
    ///
    /// The server could not be opened (see [`Connection::open`]).
    pub(super) async fn open(
        server: &str,
        settings: Settings,
        on_notice: OnNotice,
    ) -> Result<(Held, Opened), Failure> {
        if settings.launch.is_none()
            || settings
                .config
                .get("credentialSource")
                .and_then(Value::as_str)
                == Some("acp")
            || settings.config.get("shared") == Some(&Value::Bool(false))
        {
            let connection = Connection::open(server, settings, on_notice).await?;
            return Ok((Held::Own(Box::new(connection)), Opened::Started));
        }
        let pool = pool();
        let identity = json!({
            "server": server,
            "config": settings.config,
            "launch": settings.launch,
        });
        let key = identity.as_object().map_or_default(catalog::fingerprint);
        let entry = {
            let mut entries = pool.entries.lock().unwrap_or_else(PoisonError::into_inner);
            entries.retain(|_, entry| {
                Arc::strong_count(entry) > 1
                    || entry
                        .try_lock()
                        .map_or(true, |open| open.strong_count() > 0)
            });
            Arc::clone(entries.entry(key).or_default())
        };
        let mut open = entry.lock().await;
        let holder = pool.next_holder.fetch_add(1, Ordering::SeqCst);
        if let Some(shared) = open
            .upgrade()
            .filter(|shared| shared.connection.serves(&settings))
        {
            shared
                .listeners
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .insert(holder, on_notice);
            return Ok((Held::Shared(Hold { holder, shared }), Opened::Joined));
        }
        let listeners: Listeners = Arc::new(Mutex::new(HashMap::from([(holder, on_notice)])));
        let heard = Arc::clone(&listeners);
        let fan_out: OnNotice = Arc::new(move |message| {
            // Each listener is called outside the lock: one may drop its
            // hold from what it hears.
            let listening: Vec<OnNotice> = heard
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .values()
                .cloned()
                .collect();
            for listener in listening {
                listener(message);
            }
        });
        let name = server.to_string();
        let opening = pool
            .runtime
            .spawn(async move { Connection::open(&name, settings, fan_out).await });
        let _abandoned = AbortOnDrop(opening.abort_handle());
        let connection = opening.await.map_err(|_| {
            Failure::new(
                FailureKind::Startup,
                format!("MCP stdio server '{server}' could not be started"),
            )
        })??;
        let shared = Arc::new(Shared {
            connection,
            listeners,
            subscribers: Mutex::default(),
        });
        *open = Arc::downgrade(&shared);
        Ok((Held::Shared(Hold { holder, shared }), Opened::Started))
    }

    /// Start or end this session's subscription to the resource at `uri`. On
    /// a shared server, only the first subscriber's start and the last one's
    /// end reach the server.
    ///
    /// # Errors
    ///
    /// The server offers no resource subscriptions, or the request failed.
    pub(super) async fn subscription(
        &self,
        uri: &str,
        change: Subscription,
    ) -> Result<(), Failure> {
        let hold = match self {
            Held::Own(connection) => return connection.subscription(uri, change).await,
            Held::Shared(hold) => hold,
        };
        let sent = {
            let mut subscribers = hold.shared.subscribers();
            match change {
                Subscription::Start => {
                    let holders = subscribers.entry(uri.to_string()).or_default();
                    holders.insert(hold.holder);
                    holders.len() == 1
                }
                Subscription::End => match subscribers.get_mut(uri) {
                    Some(holders) => {
                        holders.remove(&hold.holder);
                        let last = holders.is_empty();
                        if last {
                            subscribers.remove(uri);
                        }
                        last
                    }
                    None => true,
                },
            }
        };
        if !sent {
            return Ok(());
        }
        let outcome = hold.shared.connection.subscription(uri, change).await;
        if let (Err(_), Subscription::Start) = (&outcome, change) {
            if let Some(holders) = hold.shared.subscribers().get_mut(uri) {
                holders.remove(&hold.holder);
            }
        }
        outcome
    }

    /// Close the connection: the session's own is ended (a stdio server
    /// reaped, an HTTP session released); a hold is released, and the shared
    /// server ended and reaped, on the pool's runtime, when it was the last.
    pub(super) async fn close(self) {
        match self {
            Held::Own(connection) => connection.shutdown().await,
            Held::Shared(hold) => {
                let shared = Arc::clone(&hold.shared);
                drop(hold);
                if let Some(last) = Arc::into_inner(shared) {
                    // Dropped before it ends (the session's shutdown limit),
                    // the reaping goes on without it.
                    let _ = pool().runtime.spawn(last.connection.shutdown()).await;
                }
            }
        }
    }
}
