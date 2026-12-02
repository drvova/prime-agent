//! What a server's configuration resolves to before it is opened: the stored
//! credential bound to its endpoint, and how a stdio server is started (its
//! environment and working directory, read from the session's scope).
//!
//! Credentials live in the agent directory's `auth.json`, written by the
//! host's login and refresh; this side only reads them.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::Serialize;
use serde_json::{Map, Value};

use super::{Failure, FailureKind};

/// The variables a stdio server inherits from this process; everything else
/// it gets is named by its configuration.
const INHERITED_ENV: [&str; 7] = [
    "HOME",
    "PATH",
    "TMPDIR",
    "TEMP",
    "TMP",
    "SystemRoot",
    "WINDIR",
];

/// A server's configuration as the host resolved it, with the credential it
/// is opened with. A connection is reused only while all of it is unchanged.
#[derive(Clone, PartialEq)]
pub(super) struct Settings {
    /// The `mcp.config` reply.
    pub(super) config: Map<String, Value>,
    /// The bearer token an HTTP server is sent, when it has one: a rotated
    /// token reopens the connection.
    pub(super) bearer: Option<String>,
    /// How a stdio server is started; `None` for an HTTP server.
    pub(super) launch: Option<Launch>,
}

/// What a stdio server is started with beyond its configuration, resolved
/// from the session's scope: its whole environment, and the directory it
/// runs in when the configuration names none. Sessions share one server
/// only when these are equal too.
#[derive(Clone, PartialEq, Serialize)]
pub(super) struct Launch {
    pub(super) env: BTreeMap<String, String>,
    /// The values the configuration added to the inherited ones: the secrets
    /// a diagnostic must not show.
    #[serde(skip)]
    pub(super) added: Vec<String>,
    /// The session's working directory, when the configuration names no
    /// `cwd` and the session has one.
    pub(super) cwd: Option<PathBuf>,
}

/// The failure of a connection that has no usable credentials.
pub(super) fn unavailable(server: &str) -> Failure {
    Failure::new(
        FailureKind::CredentialsUnavailable,
        format!(
            "MCP credentials for '{server}' are not available. Ask the user to connect it \
             (/plugins or /mcp login {server}); do not ask them to set environment variables."
        ),
    )
}

/// The stored credential of `server`, only when it is bound to exactly `url`:
/// a token that is unbound, or bound to another endpoint (a login that
/// finished after the server was retargeted), is never sent.
pub(super) async fn stored(
    agent_dir: Option<&Path>,
    server: &str,
    url: &str,
) -> Option<Map<String, Value>> {
    let text = tokio::fs::read(agent_dir?.join("auth.json")).await.ok()?;
    let mut all = serde_json::from_slice::<Map<String, Value>>(&text).ok()?;
    let Some(Value::Object(credential)) = all.remove(&format!("mcp:{server}")) else {
        return None;
    };
    (credential.get("endpoint").and_then(Value::as_str) == Some(url)).then_some(credential)
}

/// A stored key as the host reads it: a literal, or the name of a set
/// environment variable. A `!command` value is the host's to run and
/// resolves to nothing here.
pub(super) fn stored_key(value: &str) -> String {
    let value = value.trim();
    if value.is_empty() || value.starts_with('!') {
        return String::new();
    }
    pa_types::session_scope::var(value)
        .ok()
        .filter(|resolved| !resolved.trim().is_empty())
        .map_or_else(|| value.to_string(), |resolved| resolved.trim().to_string())
}

/// How the current session starts the stdio server `config` describes.
///
/// # Errors
///
/// The configuration's `env` is malformed, or names a variable the session
/// does not have.
pub(super) fn launch(config: &Map<String, Value>) -> Result<Launch, Failure> {
    let invalid = |reason: &str| Failure::new(FailureKind::Invalid, reason.to_string());
    // As a command started in the session's scope: its directory when it is
    // one, unless the configuration names the server's own.
    let cwd = match config.get("cwd") {
        None | Some(Value::Null) => pa_types::session_scope::current()
            .map(|scope| scope.cwd().to_path_buf())
            .filter(|cwd| cwd.is_dir()),
        Some(_) => None,
    };
    let mut env: BTreeMap<String, String> = INHERITED_ENV
        .iter()
        .filter_map(|name| {
            Some((
                (*name).to_string(),
                pa_types::session_scope::var(name).ok()?,
            ))
        })
        .collect();
    let declared = match config.get("env") {
        None | Some(Value::Null) => {
            return Ok(Launch {
                env,
                added: Vec::new(),
                cwd,
            });
        }
        Some(Value::Object(declared)) => declared,
        Some(Value::Bool(_) | Value::Number(_) | Value::String(_) | Value::Array(_)) => {
            return Err(invalid("the MCP stdio env must be an object"));
        }
    };
    // A server the ACP client supplied carries literal values; a settings
    // entry only names variables of this process.
    let literal = config.get("credentialSource").and_then(Value::as_str) == Some("acp");
    let mut added = Vec::new();
    for (name, value) in declared {
        let resolved = if literal {
            value
                .as_str()
                .map(str::to_string)
                .ok_or_else(|| invalid("an ACP MCP stdio env must contain string values"))?
        } else {
            let source = value
                .as_object()
                .filter(|reference| reference.len() == 1)
                .and_then(|reference| reference.get("env"))
                .and_then(Value::as_str)
                .ok_or_else(|| {
                    invalid("MCP stdio env values must use {\"env\": \"NAME\"} references")
                })?;
            pa_types::session_scope::var(source).map_err(|_| {
                Failure::new(
                    FailureKind::Invalid,
                    format!("the MCP stdio environment reference for '{name}' is unavailable"),
                )
            })?
        };
        added.push(resolved.clone());
        env.insert(name.clone(), resolved);
    }
    Ok(Launch { env, added, cwd })
}
