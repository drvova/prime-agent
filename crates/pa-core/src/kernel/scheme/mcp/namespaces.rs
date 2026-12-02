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
use super::updates::Updates;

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

/// A change waiting for the engine, and whether a cell has told the model of
/// it yet.
#[derive(Debug)]
struct Waiting {
    change: Change,
    announced: bool,
}

/// The tools a server's namespace was defined from, and the functions it
/// defined.
type Defined = (Vec<Value>, Vec<String>);

/// The most functions a mount notice names; [`prompt_docs`] lists as many.
const LISTED_FUNCTIONS: usize = 40;

/// A session's namespaces: the functions defined per server, and the
/// changes waiting for the engine.
#[derive(Debug, Default)]
pub(in crate::kernel::scheme) struct Namespaces {
    /// Per server: the tools its namespace was defined from, and the
    /// functions it defined.
    defined: Mutex<BTreeMap<String, Defined>>,
    pending: Mutex<BTreeMap<String, Waiting>>,
    /// The servers' own notifications, whose `[mcp]` lines ride the same
    /// notice.
    updates: Updates,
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
            pending.insert(
                server.to_string(),
                Waiting {
                    change: Change::Define(tools),
                    announced: false,
                },
            );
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
                .insert(
                    server.to_string(),
                    Waiting {
                        change: Change::Remove,
                        announced: false,
                    },
                );
        }
    }

    /// The servers' notifications.
    pub(super) fn updates(&self) -> &Updates {
        &self.updates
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

    /// The mount notice of every waiting change no cell has told the model
    /// of yet, which then counts as told, and the servers' notifications
    /// waiting: what the cell that opened, changed or retired a server prints
    /// at its end, so the model learns the functions it can call from the
    /// next cell on, and what changed while it ran.
    pub(in crate::kernel::scheme) fn notice(&self) -> Option<String> {
        let defined = self.defined.lock().unwrap_or_else(PoisonError::into_inner);
        let mut pending = self.pending.lock().unwrap_or_else(PoisonError::into_inner);
        let mut lines: String = pending
            .iter_mut()
            .filter(|(_, waiting)| !waiting.announced)
            .filter_map(|(server, waiting)| {
                waiting.announced = true;
                notice_line(server, &waiting.change, defined.get(server))
            })
            .collect();
        lines.push_str(&self.updates.notice());
        (!lines.is_empty()).then_some(lines)
    }

    /// Load every waiting change into `engine`. Runs on the engine's thread
    /// between cells; a change that fails to load is logged and dropped.
    /// Answers the mount notice of the changes no cell has told the model of
    /// (a server a background listing opened between cells) and the servers'
    /// notifications that came between cells, for the cell about to run to
    /// print; a kernel's start has none to tell, since the system prompt
    /// names what the catalog keeps.
    pub(in crate::kernel::scheme) fn apply(&self, engine: &mut dyn KernelEngine) -> Option<String> {
        let pending =
            std::mem::take(&mut *self.pending.lock().unwrap_or_else(PoisonError::into_inner));
        let mut lines = String::new();
        for (server, Waiting { change, announced }) in pending {
            let mut defined = self.defined.lock().unwrap_or_else(PoisonError::into_inner);
            if !announced {
                if let Some(line) = notice_line(&server, &change, defined.get(&server)) {
                    lines.push_str(&line);
                }
            }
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
        lines.push_str(&self.updates.notice());
        (!lines.is_empty()).then_some(lines)
    }
}

/// How a function is called: `(server/tool #:a #:b)`.
fn call_form(function: &Function<'_>) -> String {
    let mut form = format!("({}", function.name);
    for keyword in &function.keywords {
        let _ = write!(form, " #:{keyword}");
    }
    form.push(')');
    form
}

/// The forms of `functions`, at most [`LISTED_FUNCTIONS`], and how to list the rest.
fn listed(
    server: &str,
    functions: &[Function<'_>],
    form: fn(&Function<'_>) -> String,
) -> Vec<String> {
    let mut listed: Vec<String> = functions.iter().take(LISTED_FUNCTIONS).map(form).collect();
    if functions.len() > LISTED_FUNCTIONS {
        listed.push(format!(
            "and {} more: (mcp-list {})",
            functions.len() - LISTED_FUNCTIONS,
            string_literal(server)
        ));
    }
    listed
}

/// One line telling the model what `change` does to `server`'s functions,
/// given what its namespace defined before; `None` when it changes no name.
fn notice_line(server: &str, change: &Change, before: Option<&Defined>) -> Option<String> {
    match change {
        Change::Define(tools) => {
            let functions = functions(server, tools);
            if functions.is_empty() {
                return None;
            }
            let forms = listed(server, &functions, call_form).join(", ");
            Some(match before {
                None => format!(
                    "[mcp] {server} is mounted: call its tools as functions from the next cell: {forms}\n"
                ),
                Some(_) => format!(
                    "[mcp] {server} changed its tools; from the next cell its functions are: {forms}\n"
                ),
            })
        }
        Change::Remove => before
            .map(|_| format!("[mcp] {server} is no longer configured: its functions now raise\n")),
    }
}

/// The MCP part of the system prompt the catalog in `agent_dir` gives
/// `servers` (the session's enabled ones) under `detail`: one line per
/// server the catalog keeps, naming its functions (`catalog`) or their
/// keywords and descriptions too (`full`); nothing when `off`.
pub(crate) fn prompt_docs(
    agent_dir: &std::path::Path,
    servers: &[String],
    detail: crate::settings::types::McpPromptDocsSetting,
) -> Vec<String> {
    use crate::settings::types::McpPromptDocsSetting;
    let form: fn(&Function<'_>) -> String = match detail {
        McpPromptDocsSetting::Off => return Vec::new(),
        McpPromptDocsSetting::Catalog => |function| function.name.clone(),
        McpPromptDocsSetting::Full => |function| {
            let summary = function
                .description
                .lines()
                .next()
                .unwrap_or_default()
                .trim();
            let summary: String = summary.chars().take(120).collect();
            if summary.is_empty() {
                call_form(function)
            } else {
                format!("{}: {summary}", call_form(function))
            }
        },
    };
    let kept = super::catalog::read(agent_dir);
    servers
        .iter()
        .filter_map(|server| {
            let entry = kept.get(server)?;
            let functions = functions(server, &entry.tools);
            (!functions.is_empty()).then(|| match detail {
                McpPromptDocsSetting::Full => format!(
                    "`{server}`:\n  - {}",
                    listed(server, &functions, form).join("\n  - ")
                ),
                McpPromptDocsSetting::Off | McpPromptDocsSetting::Catalog => format!(
                    "`{server}`: {}",
                    listed(server, &functions, form).join(", ")
                ),
            })
        })
        .collect()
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
pub(super) fn string_literal(text: &str) -> String {
    serde_json::to_string(text).unwrap_or_else(|_| "\"\"".to_string())
}

/// One function of a server's namespace.
struct Function<'a> {
    /// `server/tool`.
    name: String,
    /// The tool it calls.
    tool: &'a str,
    /// Its keyword options, in the schema's order.
    keywords: Vec<&'a str>,
    /// The tool's description.
    description: &'a str,
}

/// The functions of `server`'s namespace from `tools`: one per tool whose
/// name keeps a character, the first of colliding names only.
fn functions<'a>(server: &str, tools: &'a [Value]) -> Vec<Function<'a>> {
    let Some(prefix) = symbol_part(server) else {
        return Vec::new();
    };
    let mut functions: Vec<Function<'a>> = Vec::new();
    for tool in tools {
        let Some(tool_name) = tool.get("name").and_then(Value::as_str) else {
            continue;
        };
        let Some(part) = symbol_part(tool_name) else {
            continue;
        };
        let name = format!("{prefix}/{part}");
        if functions.iter().any(|function| function.name == name) {
            continue;
        }
        let keywords = tool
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
        functions.push(Function {
            name,
            tool: tool_name,
            keywords,
            description: tool
                .get("description")
                .and_then(Value::as_str)
                .unwrap_or_default(),
        });
    }
    functions
}

/// The definitions of `server`'s namespace from `tools`, and the names they
/// define.
pub(super) fn source(server: &str, tools: &[Value]) -> (String, Vec<String>) {
    let mut source = String::new();
    let mut names = Vec::new();
    for function in functions(server, tools) {
        let mut parameters = String::from("[%arguments #f]");
        let mut pairs = String::new();
        for (index, property) in function.keywords.iter().enumerate() {
            let _ = write!(parameters, " #:{property} [%a{index} %mcp-absent]");
            let _ = write!(pairs, " (cons '{property} %a{index})");
        }
        let _ = writeln!(
            source,
            "({DEFINE} ({name} {parameters})\n  (%mcp-namespace {who} {server} {tool} %arguments (list{pairs})))",
            name = function.name,
            who = string_literal(&function.name),
            server = string_literal(server),
            tool = string_literal(function.tool),
        );
        names.push(function.name);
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

    /// The prompt lists each enabled server the catalog keeps: its functions'
    /// names under `catalog`, their keywords and first description line under
    /// `full`, nothing under `off`.
    #[test]
    fn the_prompt_lists_each_kept_servers_functions_at_its_detail() {
        use crate::settings::types::McpPromptDocsSetting;
        let agent_dir = tempfile::tempdir().unwrap();
        super::super::catalog::record(
            agent_dir.path(),
            "files",
            super::super::catalog::Entry {
                fingerprint: "f".to_string(),
                tools: vec![
                    json!({"name": "echo", "description": "Echo it back.\nMore.",
                           "inputSchema": {"properties": {"message": {}}}}),
                    json!({"name": "pid"}),
                ],
            },
        );
        let servers = ["files".to_string(), "uncatalogued".to_string()];
        let docs = |detail| prompt_docs(agent_dir.path(), &servers, detail);
        assert_eq!(
            [
                docs(McpPromptDocsSetting::Off),
                docs(McpPromptDocsSetting::Catalog),
                docs(McpPromptDocsSetting::Full),
            ],
            [
                Vec::new(),
                vec!["`files`: files/echo, files/pid".to_string()],
                vec![
                    "`files`:\n  - (files/echo #:message): Echo it back.\n  - (files/pid)"
                        .to_string()
                ],
            ]
        );
    }
}
