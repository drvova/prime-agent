//! The factory: state-machine workflows of spawned child agents, offered to
//! a session's Scheme kernel.
//!
//! A factory specification is a declarative state machine of subagent
//! states: entry states, guarded transitions, bounded re-entry. The dag form
//! is sugar that compiles to machine form. `spec` is the write-time dry run
//! for both forms and the canonicalizer; `executor` runs canonical machines
//! through the session's supervisor, keeping each run alive between cells on
//! a task of its own; `library` is the `MACHINE.md` machine library.
//!
//! The factory is on by default: while the `factory.enabled` setting is off
//! (the user turns it off with `/factory off`), running, inspecting and
//! steering refuse with one message. The guide, validation and the
//! library stay available.
//!
//! Scheme reaches all of it through one primitive,
//! `(%factory-request-json operation payload-json)`, behind these functions
//! (see `factory/api.scm` for each one's reply):
//!
//! - `(factory-run spec-id #:name label)`, `(factory-run #:resume run-id)`:
//!   the run API. A run is read, waited for and stopped with the job verbs
//!   (`jobs.rs`), which send this module's `status`, `graph`, `watch`, `stop`,
//!   `runs` and `has-run` operations.
//! - `(factory-run spec #:check form)`: the dry run (`validate`,
//!   `canonicalize`, `compile-dag`, `topological-order`).
//! - The machine library is the harness store's: `(harness-query #:view
//!   "machines")`, `(harness-put "factory" name "" #:import path)` and
//!   `(harness-put "factory" name "" #:export out #:overwrite #t)` send
//!   `list-machines`, `import-machine` and `export-machine`
//!   (`host_api/harness.scm`), which is why `%factory` is defined in the host
//!   API's load order ([`BRIDGE`]).
//! - `(api-help "factory")` prints the guide ([`HELP`]) after the reference.

use anyhow::anyhow;
use serde_json::{json, Value};

use super::engine::{Arity, KernelEngine, Reply};

use super::native::CellSignal;

mod binding;
#[cfg(test)]
mod corpus_tests;
mod executor;
#[cfg(test)]
mod executor_edge_tests;
#[cfg(test)]
mod executor_race_tests;
#[cfg(test)]
mod executor_tests;
mod library;
mod naming;
mod python_state;
mod python_text;
mod report;
mod run;
mod settlement;
mod spec;
#[cfg(test)]
mod spec_tests;
mod store;
#[cfg(test)]
mod surface_tests;
#[cfg(test)]
mod test_host;

pub(super) use executor::Executor;
pub(super) use spec::validate_factory_spec;
pub use store::FactoryEnvironment;

/// `%factory` and `%factory-with`, loaded by the host API right after its
/// bridge (whose `%exact-integers` they use), once [`register`] has defined
/// `%factory-request-json`: the harness functions reach the machine library
/// through them.
pub(super) const BRIDGE: &str = include_str!("factory/bridge.scm");

/// The Scheme side of the factory API, defined in every session engine
/// after the host API is loaded ([`load`]).
pub(super) const API: &str = include_str!("factory/api.scm");

/// The agent-facing guide `(api-help "factory")` prints after the topic's
/// reference: authoring rules, guards, joins, cycles, foreach, budgets, and
/// the API with examples.
pub(crate) const HELP: &str = include_str!("factory/help.md");

impl Executor {
    /// Answer one factory request from Scheme.
    async fn answer(&self, operation: &str, payload: &Value) -> anyhow::Result<Value> {
        let text = |key: &str| {
            payload[key]
                .as_str()
                .ok_or_else(|| anyhow!("factory {operation}: {key} must be a string"))
        };
        match operation {
            "run" => {
                self.run(
                    text("spec_id")?,
                    payload["name"].as_str().map(str::to_string),
                )
                .await
            }
            "status" => self.status(text("run_id")?),
            "stop" => self.stop(text("run_id")?).await,
            "resume" => self.resume(text("run_id")?).await,
            "graph" => self.graph(payload["ref"].as_str(), report::Detail::Full),
            // The job verbs' lookup and listing: a factory that is off has no
            // run to find or list, and says so without refusing.
            "has-run" => Ok(json!(self.find_run(text("run_id")?).is_some())),
            "runs" => match self.environment().require_enabled() {
                Ok(()) => self.graph(None, report::Detail::Full),
                Err(_) => Ok(json!({ "runs": [] })),
            },
            "watch" => {
                let timeout = payload["timeout"]
                    .as_f64()
                    .ok_or_else(|| anyhow!("timeout must be a non-negative number of seconds"))?;
                self.watch(text("run_id")?, timeout, report::Detail::Full)
                    .await
            }
            "help" => Ok(json!(HELP)),
            "validate" => Ok(json!(spec::validate_factory_spec(&payload["spec"]))),
            "canonicalize" => {
                spec::canonicalize_factory_spec(&payload["spec"]).map_err(|errors| anyhow!(errors))
            }
            "compile-dag" => Ok(match spec::compile_factory_dag(&payload["dag"]) {
                Ok(machine) => json!({"machine": machine, "errors": []}),
                Err(errors) => json!({"machine": null, "errors": errors}),
            }),
            "topological-order" => spec::topological_order(&payload["nodes"])
                .map(|order| json!(order))
                .map_err(|error| anyhow!(error)),
            "list-machines" => Ok(json!(library::scan_library(self.environment()).0)),
            "import-machine" => library::import_machine(
                self.environment(),
                &self.session_path(text("path")?),
                payload["name"].as_str(),
            )
            .map_err(|error| anyhow!(error)),
            "export-machine" => self.export_machine(
                text("target")?,
                text("out")?,
                if payload["overwrite"] == true {
                    library::Overwrite::Replace
                } else {
                    library::Overwrite::Refuse
                },
            ),
            unknown => Err(anyhow!("unknown factory operation: {unknown}")),
        }
    }
}

/// Define `%factory-request-json` in a session's engine, before its host
/// API loads [`BRIDGE`]. Requests are answered by `executor`; one that
/// outlives its cell (the cell was stopped) finishes on its own, so a run is
/// never left half started. Must be called from within a tokio runtime.
pub(super) fn register(
    engine: &mut dyn KernelEngine,
    executor: Executor,
    cell: CellSignal,
    admission: &crate::kernel::call_policy::Admission,
) {
    let runtime = tokio::runtime::Handle::current();
    let admission = admission.clone();
    engine.define_primitive(
        "%factory-request-json",
        Arity::Exactly(2),
        std::sync::Arc::new(move |arguments| {
            let operation = arguments.text(0)?.to_string();
            let payload = arguments.text(1)?;
            let signal = cell
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .clone();
            let executor = executor.clone();
            let answered = serde_json::from_str::<Value>(payload)
                .map_err(|error| anyhow!("the payload is not JSON: {error}"))
                .and_then(|payload| {
                    admission.admit(crate::kernel::call_policy::CallKind::Native {
                        family: crate::kernel::call_policy::NativeFamily::Factory,
                        name: &operation,
                    })?;
                    runtime.block_on(async move {
                        let work =
                            tokio::spawn(
                                async move { executor.answer(&operation, &payload).await },
                            );
                        tokio::select! {
                            biased;
                            () = signal.cancelled() => {
                                Err(anyhow!("the factory call was left: its cell was stopped"))
                            }
                            joined = work => joined
                                .map_err(|error| anyhow!("the factory call failed: {error}"))?,
                        }
                    })
                });
            let reply = match answered {
                Ok(value) => json!({ "value": value }),
                Err(error) => json!({ "error": format!("{error:#}") }),
            };
            Ok(Reply::Text(reply.to_string()))
        }),
    );
}

/// Define the factory API in a session's engine, whose host API (and with it
/// [`BRIDGE`]) is already loaded.
///
/// # Errors
///
/// The Scheme definitions failed to load.
pub(super) fn load(engine: &mut dyn KernelEngine) -> anyhow::Result<()> {
    engine
        .load(API)
        .map_err(|error| anyhow!("the Scheme factory API failed to load: {error}"))
}

/// The `prime-agent factory` subcommands' JSON facade: answer one payload
/// (`{op: "list"}`, `{op: "import", path}`, `{op: "export", name, out}`)
/// against the machine library of `agent_dir` with `{ok: true, ...}` or
/// `{ok: false, errors: [...]}`. Paths in the payload are used as given.
#[must_use]
pub fn factory_cli_dispatch(payload: &Value, agent_dir: &std::path::Path) -> Value {
    library::cli_dispatch(
        payload,
        &FactoryEnvironment::for_session(agent_dir.to_path_buf(), None),
    )
}
