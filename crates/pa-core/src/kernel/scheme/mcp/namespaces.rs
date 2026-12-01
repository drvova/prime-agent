//! MCP namespaces: each server's tools as Scheme functions,
//! `(server/tool #:argument value ...)`, beside the generic `mcp-call`.
//!
//! A namespace function is generated from the tool's `inputSchema`: each
//! property (in the schema's order, at most 64) whose name can be a keyword (a letter or `_`, then letters,
//! digits, `_` or `-`) is a `#:name` option, and one optional positional
//! hash carries any argument (keys the keywords cannot spell); a keyword's
//! value wins over the hash's. The function calls the tool through the same
//! operation `mcp-call` sends (`call_tool`), so the server's policy, the
//! schema's argument check, the call policy and the errors are the same; it
//! is loaded through the call contracts, so an option the tool does not
//! declare is refused before anything is sent.
//!
//! Names: `server/tool`, each part as the server and the tool name it, with
//! every character outside ASCII letters, digits and `_-!?*+<>=` written as
//! `-`. A tool whose name collides with an earlier tool's after that is left
//! out of the namespace (`mcp-call` still reaches it). A server whose name
//! has no character a symbol keeps has no namespace.
//!
//! When: the kernel defines a namespace for every server the catalog
//! ([`super::catalog`]) keeps as it starts, and for a server whose connection
//! opens with tools that differ from what its namespace was built from, before
//! the next cell. A server the host no longer declares (or disables) on
//! `mcp-reload` has each of its functions redefined to raise that it is gone.

use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::sync::{Mutex, PoisonError};

use serde_json::Value;

use super::super::engine::KernelEngine;

/// The form the generated sources define with, spelled apart from the
/// templates so that a scan for the kernel's own `(define (...` forms
/// (`tests/prompt_guards.rs`) never reads a template as a kernel function:
/// the generated functions are documented as a convention, not one by one.
const DEFINE: &str = "define";

/// The most keyword options one function takes; past them the hash carries
/// the rest.
const MAX_KEYWORDS: usize = 64;

/// What a server's namespace is waiting to become before the next cell.
#[derive(Debug, Clone, PartialEq)]
enum Change {
    /// Defined from these tools.
    Define(Vec<Value>),
    /// Every function it defined raises that the server is gone.
    Remove,
}

/// The tools a server's namespace was defined from, and the functions it
/// defined.
type Defined = (Vec<Value>, Vec<String>);

/// A session's namespaces: the functions defined per server, and the
/// changes waiting for the engine.
#[derive(Debug, Default)]
pub(in crate::kernel::scheme) struct Namespaces {
    /// Per server: the tools its namespace was defined from, and the
    /// functions it defined.
    defined: Mutex<BTreeMap<String, Defined>>,
    pending: Mutex<BTreeMap<String, Change>>,
}

impl Namespaces {
    /// Define `server`'s namespace from `tools` before the next cell, unless
    /// it is already defined from the same tools.
    pub(super) fn define(&self, server: &str, tools: Vec<Value>) {
        let unchanged = self
            .defined
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(server)
            .is_some_and(|(defined, _)| *defined == tools);
        let mut pending = self.pending.lock().unwrap_or_else(PoisonError::into_inner);
        if unchanged {
            pending.remove(server);
        } else {
            pending.insert(server.to_string(), Change::Define(tools));
        }
    }

    /// Retire `server`'s namespace before the next cell, when it has one.
    pub(super) fn remove(&self, server: &str) {
        let known = self
            .defined
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .contains_key(server);
        if known {
            self.pending
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .insert(server.to_string(), Change::Remove);
        }
    }

    /// The servers whose namespaces are defined.
    pub(super) fn servers(&self) -> Vec<String> {
        self.defined
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .keys()
            .cloned()
            .collect()
    }

    /// Load every waiting change into `engine`. Runs on the engine's thread
    /// between cells; a change that fails to load is logged and dropped.
    pub(in crate::kernel::scheme) fn apply(&self, engine: &mut dyn KernelEngine) {
        let pending =
            std::mem::take(&mut *self.pending.lock().unwrap_or_else(PoisonError::into_inner));
        for (server, change) in pending {
            let mut defined = self.defined.lock().unwrap_or_else(PoisonError::into_inner);
            let source = match &change {
                Change::Define(tools) => {
                    let (source, names) = source(&server, tools);
                    // A function the server no longer offers is retired too.
                    let retired: Vec<String> =
                        defined.get(&server).map_or_default(|(_, before)| {
                            before
                                .iter()
                                .filter(|name| !names.contains(name))
                                .cloned()
                                .collect()
                        });
                    defined.insert(server.clone(), (tools.clone(), names));
                    format!("{source}{}", removal_source(&server, &retired))
                }
                Change::Remove => match defined.remove(&server) {
                    Some((_, names)) => removal_source(&server, &names),
                    None => continue,
                },
            };
            drop(defined);
            if source.is_empty() {
                continue;
            }
            if let Err(error) = engine.load(&source) {
                tracing::warn!("the MCP namespace of '{server}' failed to load: {error}");
            }
        }
    }
}

/// `name` as one part of a namespace function's name: `None` when nothing of
/// it is left.
fn symbol_part(name: &str) -> Option<String> {
    let part: String = name
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || "_-!?*+<>=".contains(c) {
                c
            } else {
                '-'
            }
        })
        .collect();
    part.chars().any(|c| c != '-').then_some(part)
}

/// Whether a property can be a keyword option.
fn keyword_name(name: &str) -> bool {
    let mut chars = name.chars();
    chars
        .next()
        .is_some_and(|first| first.is_ascii_alphabetic() || first == '_')
        && chars.all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
}

/// A Scheme string literal of `text`.
fn string_literal(text: &str) -> String {
    serde_json::to_string(text).unwrap_or_else(|_| "\"\"".to_string())
}

/// The definitions of `server`'s namespace from `tools`, and the names they
/// define.
pub(super) fn source(server: &str, tools: &[Value]) -> (String, Vec<String>) {
    let Some(prefix) = symbol_part(server) else {
        return (String::new(), Vec::new());
    };
    let mut source = String::new();
    let mut names = Vec::new();
    for tool in tools {
        let Some(tool_name) = tool.get("name").and_then(Value::as_str) else {
            continue;
        };
        let Some(part) = symbol_part(tool_name) else {
            continue;
        };
        let function = format!("{prefix}/{part}");
        if names.contains(&function) {
            continue;
        }
        let properties: Vec<&str> = tool
            .pointer("/inputSchema/properties")
            .and_then(Value::as_object)
            .map_or_default(|properties| {
                properties
                    .keys()
                    .map(String::as_str)
                    .filter(|name| keyword_name(name))
                    .take(MAX_KEYWORDS)
                    .collect()
            });
        let mut parameters = String::from("[%arguments #f]");
        let mut pairs = String::new();
        for (index, property) in properties.iter().enumerate() {
            let _ = write!(parameters, " #:{property} [%a{index} %mcp-absent]");
            let _ = write!(pairs, " (cons '{property} %a{index})");
        }
        let _ = writeln!(
            source,
            "({DEFINE} ({function} {parameters})\n  (%mcp-namespace {who} {server} {tool} %arguments (list{pairs})))",
            who = string_literal(&function),
            server = string_literal(server),
            tool = string_literal(tool_name),
        );
        names.push(function);
    }
    (source, names)
}

/// Definitions that turn each of `names` into a function raising that
/// `server` is gone.
fn removal_source(server: &str, names: &[String]) -> String {
    let mut source = String::new();
    for name in names {
        let _ = writeln!(
            source,
            "({DEFINE} ({name} . %rest)\n  (%mcp-raise {}))",
            string_literal(&format!(
                "{name}: MCP server '{server}' is no longer configured; see (mcp-list #:kind \"connections\")"
            ))
        );
    }
    source
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    /// One function per tool, its keyword-able properties as options and the
    /// rest through the hash; names written as symbols keep them; a
    /// colliding tool is left out.
    #[test]
    fn a_servers_tools_become_one_function_each() {
        let tools = vec![
            json!({"name": "create_issue", "inputSchema": {"properties": {
                "title": {}, "body": {}, "has space": {}, "9lives": {}}}}),
            json!({"name": "list.repos", "inputSchema": {}}),
            json!({"name": "list repos"}),
        ];
        assert_eq!(
            source("my server", &tools),
            (
                "(define (my-server/create_issue [%arguments #f] #:title [%a0 %mcp-absent] #:body [%a1 %mcp-absent])\n  (%mcp-namespace \"my-server/create_issue\" \"my server\" \"create_issue\" %arguments (list (cons 'title %a0) (cons 'body %a1))))\n\
                 (define (my-server/list-repos [%arguments #f])\n  (%mcp-namespace \"my-server/list-repos\" \"my server\" \"list.repos\" %arguments (list)))\n"
                    .to_string(),
                vec![
                    "my-server/create_issue".to_string(),
                    "my-server/list-repos".to_string()
                ],
            )
        );
    }
}
