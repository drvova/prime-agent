//! The MCP tool catalog: each server's last tool list, kept across sessions so
//! a session's kernel can define the server's namespace ([`super::namespaces`])
//! without opening the server first.
//!
//! One document per agent dir in the agent state store
//! (`agent_state::StateFile::McpToolCatalog`, addressed by
//! `<agent dir>/mcp-tool-catalog.json`): per server id, a fingerprint of the
//! configuration the host resolved it to and its tools' `name`, `description`
//! and `inputSchema`. A connection that opens writes its server's entry
//! ([`record`]); an entry recorded under another configuration is replaced,
//! so a changed configuration invalidates what was kept. Only the tools are
//! kept: the configuration is hashed (SHA-256), never stored, and no
//! credential is part of it (a bearer is resolved beside it).

use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::path::Path;
use std::sync::{Mutex, PoisonError};

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use sha2::{Digest, Sha256};

use crate::agent_state::StateFile;

/// The file the catalog is addressed by in the agent state store.
const CATALOG_FILENAME: &str = "mcp-tool-catalog.json";

/// The tool fields an entry keeps.
const KEPT_FIELDS: [&str; 3] = ["name", "description", "inputSchema"];

/// One server's kept tool list.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub(super) struct Entry {
    /// [`fingerprint`] of the configuration the tools were listed under.
    pub(super) fingerprint: String,
    /// Each tool's `name`, `description` and `inputSchema`.
    pub(super) tools: Vec<Value>,
}

/// The stored document.
#[derive(Debug, Default, Serialize, Deserialize)]
struct Document {
    #[serde(default)]
    servers: BTreeMap<String, Entry>,
}

/// Serialises this process's read-modify-write of one document.
static WRITES: Mutex<()> = Mutex::new(());

/// The SHA-256 of a server's resolved configuration, as hex.
pub(super) fn fingerprint(config: &Map<String, Value>) -> String {
    let text = serde_json::to_string(config).unwrap_or_default();
    Sha256::digest(text.as_bytes())
        .iter()
        .fold(String::new(), |mut hex, byte| {
            let _ = write!(hex, "{byte:02x}");
            hex
        })
}

/// `tools` as an entry keeps them: each tool's kept fields only.
pub(super) fn kept_tools(tools: &[Value]) -> Vec<Value> {
    tools
        .iter()
        .filter_map(Value::as_object)
        .map(|tool| {
            Value::Object(
                KEPT_FIELDS
                    .iter()
                    .filter_map(|field| Some(((*field).to_string(), tool.get(*field)?.clone())))
                    .collect(),
            )
        })
        .collect()
}

fn read_document(agent_dir: &Path) -> Document {
    let path = agent_dir.join(CATALOG_FILENAME);
    match crate::agent_state::read_document(
        crate::agent_state::process_log(),
        StateFile::McpToolCatalog,
        &path,
    ) {
        Ok(Some(text)) => serde_json::from_str(&text).unwrap_or_else(|error| {
            tracing::warn!("the MCP tool catalog is unreadable, starting empty: {error}");
            Document::default()
        }),
        Ok(None) => Document::default(),
        Err(error) => {
            tracing::warn!("the MCP tool catalog is unreadable, starting empty: {error:#}");
            Document::default()
        }
    }
}

/// Every server's kept entry in `agent_dir`.
pub(super) fn read(agent_dir: &Path) -> BTreeMap<String, Entry> {
    read_document(agent_dir).servers
}

/// Keep `tools` as `server`'s entry under `fingerprint`, replacing what was
/// kept; whether the entry changed. A failed write is logged: the next open
/// writes it again.
pub(super) fn record(agent_dir: &Path, server: &str, entry: Entry) -> bool {
    let _held = WRITES.lock().unwrap_or_else(PoisonError::into_inner);
    let mut document = read_document(agent_dir);
    if document.servers.get(server) == Some(&entry) {
        return false;
    }
    document.servers.insert(server.to_string(), entry);
    let written = serde_json::to_string_pretty(&document)
        .map_err(anyhow::Error::from)
        .and_then(|text| {
            crate::agent_state::write_document(
                StateFile::McpToolCatalog,
                &agent_dir.join(CATALOG_FILENAME),
                text,
                crate::settings::storage::AtomicWriteOptions::default(),
            )
        });
    if let Err(error) = written {
        tracing::warn!("the MCP tool catalog was not saved: {error:#}");
    }
    true
}
