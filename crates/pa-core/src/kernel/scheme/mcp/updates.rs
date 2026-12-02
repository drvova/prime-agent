//! What servers tell this client on their own: the resources the model
//! subscribed to, the updates and list changes waiting for the next cell's
//! `[mcp]` lines, and the servers whose tool lists changed.
//!
//! An update is kept only for a resource the model subscribed to on that
//! server's current connection; a connection opened again (a reload, a
//! changed configuration, a server that ended) starts with none, since the
//! server forgot them. Repeated updates of one resource between two cells are
//! one line, and at most [`MAX_WAITING`] lines wait: past them the next cell
//! says how many were not kept.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;
use std::sync::{Mutex, PoisonError};

use serde_json::Value;

use super::namespaces::string_literal;

/// The most updates and list changes that wait for a cell.
const MAX_WAITING: usize = 64;

/// What one notification did.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Heard {
    /// A subscribed resource's update now waits for the next cell.
    ResourceUpdated,
    /// The server's tool list changed: it is listed again.
    ToolsChanged,
    /// No resource update waits for it: a changed resource list, a repeat,
    /// an unsubscribed resource, a full queue, or a notification this client
    /// does not act on.
    Nothing,
}

/// One server's waiting changes.
#[derive(Debug, Default)]
struct Waiting {
    /// Updated resources, by URI.
    resources: BTreeSet<String>,
    /// Whether its resource list changed.
    listed: bool,
}

#[derive(Debug, Default)]
struct State {
    /// Per server, the URIs subscribed to on its current connection.
    subscribed: BTreeMap<String, BTreeSet<String>>,
    waiting: BTreeMap<String, Waiting>,
    /// Lines waiting across servers.
    queued: usize,
    /// Changes past [`MAX_WAITING`] since the last cell.
    dropped: usize,
    /// Servers whose tool list changed since it was last listed.
    stale_tools: BTreeSet<String>,
}

/// A session's server notifications.
#[derive(Debug, Default)]
pub(in crate::kernel::scheme) struct Updates {
    state: Mutex<State>,
}

impl Updates {
    fn state(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// `server` has a new connection: it holds no subscription, and its tool
    /// list is fresh.
    pub(super) fn connected(&self, server: &str) {
        let mut state = self.state();
        state.subscribed.remove(server);
        state.stale_tools.remove(server);
    }

    /// The model subscribed to `uri` on `server`.
    pub(super) fn subscribe(&self, server: &str, uri: &str) {
        self.state()
            .subscribed
            .entry(server.to_string())
            .or_default()
            .insert(uri.to_string());
    }

    /// The model ended its subscription to `uri` on `server`.
    pub(super) fn unsubscribe(&self, server: &str, uri: &str) {
        if let Some(uris) = self.state().subscribed.get_mut(server) {
            uris.remove(uri);
        }
    }

    /// Whether `server`'s tool list changed since it was listed; it counts
    /// as listed from here.
    pub(super) fn take_stale_tools(&self, server: &str) -> bool {
        self.state().stale_tools.remove(server)
    }

    /// `server`'s tool list is to be listed again.
    pub(super) fn tools_changed(&self, server: &str) {
        self.state().stale_tools.insert(server.to_string());
    }

    /// Take in one notification `server` sent.
    pub(super) fn hear(&self, server: &str, message: &Value) -> Heard {
        let mut state = self.state();
        let full = state.queued >= MAX_WAITING;
        match message.get("method").and_then(Value::as_str) {
            Some("notifications/resources/updated") => {
                let Some(uri) = message.pointer("/params/uri").and_then(Value::as_str) else {
                    return Heard::Nothing;
                };
                let subscribed = state
                    .subscribed
                    .get(server)
                    .is_some_and(|uris| uris.contains(uri));
                let waits = state
                    .waiting
                    .get(server)
                    .is_some_and(|waiting| waiting.resources.contains(uri));
                if !subscribed || waits {
                    return Heard::Nothing;
                }
                if full {
                    state.dropped += 1;
                    return Heard::Nothing;
                }
                state.queued += 1;
                state
                    .waiting
                    .entry(server.to_string())
                    .or_default()
                    .resources
                    .insert(uri.to_string());
                Heard::ResourceUpdated
            }
            Some("notifications/resources/list_changed") => {
                if state
                    .waiting
                    .get(server)
                    .is_some_and(|waiting| waiting.listed)
                {
                    return Heard::Nothing;
                }
                if full {
                    state.dropped += 1;
                    return Heard::Nothing;
                }
                state.queued += 1;
                state.waiting.entry(server.to_string()).or_default().listed = true;
                Heard::Nothing
            }
            Some("notifications/tools/list_changed") => {
                state.stale_tools.insert(server.to_string());
                Heard::ToolsChanged
            }
            Some(_) | None => Heard::Nothing,
        }
    }

    /// The `[mcp]` lines of everything waiting, which then no longer waits:
    /// what the next cell prints; empty when nothing waits.
    pub(super) fn notice(&self) -> String {
        let mut state = self.state();
        let waiting = std::mem::take(&mut state.waiting);
        let dropped = std::mem::take(&mut state.dropped);
        state.queued = 0;
        drop(state);
        let mut lines = String::new();
        for (server, Waiting { resources, listed }) in waiting {
            let name = string_literal(&server);
            for uri in resources {
                let literal = string_literal(&uri);
                let _ = writeln!(
                    lines,
                    "[mcp] {server}: resource {uri} changed; read it again with (mcp-list {name} #:kind \"resources\" #:uri {literal})"
                );
            }
            if listed {
                let _ = writeln!(
                    lines,
                    "[mcp] {server}: its resource list changed; (mcp-list {name} #:kind \"resources\") lists it"
                );
            }
        }
        if dropped > 0 {
            let _ = writeln!(
                lines,
                "[mcp] {dropped} more resource changes were not kept; read the resources you subscribed to again"
            );
        }
        lines
    }
}
