//! The in-process Scheme kernel: one embedded Chez Scheme engine per
//! session (`pa-chez`, through the front end in [`chez`]), living in this
//! process instead of a child interpreter. Cells speak R6RS with a chosen
//! set of Chez's own names (`chez/prelude/names.ss`), keywords lowered by the
//! front end, read by Chez's own reader behind the kernel's refusals; values print as Chez's `write` writes them and errors
//! are Chez's conditions, and the API's maps are alists with symbol keys, JSON
//! null the symbol `null` (the golden corpus in `golden/` records what the
//! kernel answers).
//!
//! Building an engine (a sandbox with the prelude and the kernel's own
//! Scheme) takes about half a second, so the process keeps spare engines
//! built ahead of time: a session takes a spare and a replacement is built
//! in the background. Every session's engine is built on its own, never
//! copied: a copy would share interpreter state between sessions.
//!
//! A cell runs on its session's own long-lived thread, never on the async
//! runtime ([`cell`] has its whole life). What it prints goes through the session's output
//! and error ports to the call's stream and result, with the value of its
//! last form.
//! Stopping a cell interrupts the engine at its next timer slice; the engine
//! cannot unwind native code, so a host function that blocks watches the
//! cell's signal and returns on its own.
//!
//! Scheme reaches the host through one primitive, `(%host-request type
//! payload)`: the payload crosses as JSON to the session's
//! [`HostRequestHandlers`], the same handlers the Python kernel's host
//! requests reach, and the reply comes back as a Scheme value or raises.

mod api_help;
mod attach;
pub mod bench;
mod cell;
mod chez;
mod contracts;
mod deprecated;
mod engine;
#[cfg(test)]
mod golden;
mod host_api;
#[cfg(test)]
mod interleavings;
mod jobs;
mod layout;
mod limits;
pub(crate) mod literal_reads;
mod logic;

use std::future::Future;
use std::path::PathBuf;
use std::pin::Pin;
use std::sync::Arc;

use anyhow::anyhow;
use serde_json::{json, Value};

use crate::kernel::call_policy::CallKind;
use crate::kernel::cell_window::CellWindow;
use crate::kernel::shared::{
    BackgroundCellObserver, CellWaitObserver, HostRequestHandlers, HostRequestPayload,
    ReferenceLookupObserver, StepBudgetObserver, END_TURN_REQUEST_TYPE,
};
use crate::tools::kernel_cell::{
    BootstrapProgressHandler, ExecuteResult, KernelExecuteOptions, KernelExecutor,
    KernelProvisioner,
};
use crate::tools::tool_definition::AbortSignal;

mod mcp;
pub(crate) use mcp::prompt_docs as mcp_prompt_docs;
mod native;
mod rizin;
mod session;
pub mod skills;

pub use cell::StuckCellSink;
pub use native::run_elevation_helper;
pub(crate) use native::FileReads;
#[cfg(windows)]
pub(crate) use native::JobObject;

/// The kernel's functions for printing, text, JSON and the clock
/// (`language.scm`), loaded before every other source of the kernel.
const LANGUAGE: &str = include_str!("language.scm");

/// The Scheme side of the host bridge, defined in every session engine after
/// its `%host-request-json` primitive is registered.
const HOST_BRIDGE: &str = r"
(define (%host-request type payload)
  (let ([reply (%json-decode (%host-request-json type (value->jsexpr-string payload)))])
    (cond
      ;; A refusal's text, raised with its leading word as the who.
      [(assq 'error reply) => (lambda (refusal) (%raise (cdr refusal)))]
      [else (cdr (assq 'value reply))])))
";

/// `(session-info [section] refresh:)`, defined once the host API and the
/// skill loader are: what this session runs with, as one alist or one of its
/// sections.
const SESSION_INFO: &str = r#"
;; The session's facts: {id, cwd, artifact-dir, model, settings, usage,
;; skills-unavailable}, or the one `section` names. `id` and `artifact-dir`
;; are #f when the host gave none; refresh: #t re-reads the usage quotas.
;; Three sections are only read by name: "cell" is the running cell's id;
;; "models" the models backed by the user's credentials that match query:,
;; at most limit:, a list of {provider, id, name, selector, image_input};
;; "effort" the session's thinking level, and with `level` it changes it
;; from the next model call ("off", "minimal", "low", "medium", "high",
;; "xhigh", "max") and returns the effective level, raising unless the user
;; allowed it. "step-budget" is the steps of Scheme computation one cell may
;; take before it is stopped, {limit, used} (`limit` #f for none, `used` the
;; running cell's steps so far); with `steps` it sets the limit for this cell
;; from its next slice and for the session's later cells (0 for none).
;; "name" only sets: with `new-name` it renames this session,
;; or the direct child session-id: gives (a session id, a spawn handle, or a
;; subagent row; never the child's name), and returns the name the host
;; settled on. Names are unique among siblings. "reload" only acts: it
;; re-reads the skills, prompt templates, and `AGENTS.md` context files like
;; the user's /reload and returns the host's report {skillsAdded,
;; skillsRemoved, skills, promptTemplates, contextFiles, systemPromptChanged,
;; diagnostics}. The Scheme source of new or changed
;; skills loads when this cell ends, so their functions are callable from the
;; next cell; the system prompt's skill list follows from the next model call.
(define/kw (session-info [section #f]
                      [value #f]
                      refresh: [refresh #f]
                      query: [query #f]
                      limit: [limit #f]
                      session-id: [session-id #f])
  (let ([part
         (lambda (name)
           (cond
             [(equal? name "id") %session-id]
             [(equal? name "cwd") %session-cwd]
             [(equal? name "artifact-dir") %session-artifact-dir]
             [(equal? name "model") (%host-call "model.info" (%hash))]
             ;; `let*`: the requests go in this order on every engine
             ;; (a call's arguments are evaluated in no set order on Chez).
             [(equal? name "settings")
              (let* ([session (%host-call "settings.session" (%hash))]
                     [host (%host-call "settings.host" (%hash))])
                (%object 'session session 'host host))]
             [(equal? name "usage")
              (let* ([session (%host-call "usage.session" (%hash))]
                     [quotas (%host-call "usage.quotas" (%hash 'refresh refresh))])
                (%object 'session session 'quotas quotas))]
             [(equal? name "skills-unavailable") (%json-decode (%skills-unavailable-json))]
             [(equal? name "cell") (%cell "id")]
             [(equal? name "models")
              (%field (%host-call "rlm.find_models"
                                  (%hash 'query (or query "")
                                        'limit (%integer "session-info" "limit:" (or limit 8))))
                      'models)]
             [(and (equal? name "effort") value)
              (%field (%host-call "model.set_effort" (%hash 'level value)) 'thinkingLevel)]
             [(equal? name "effort") (%field (%host-call "model.info" (%hash)) 'thinkingLevel)]
             [(and (equal? name "step-budget") value)
              (%cell "step-budget" (%integer "session-info" "the step budget" value))]
             [(equal? name "step-budget") (%cell "step-budget")]
             [(equal? name "name")
              (%field (%host-call "rlm.rename"
                                  (%options (%hash 'name value)
                                            'session_id
                                            (and session-id
                                                 (%child-selector "session-info" session-id))))
                      'name)]
             [(equal? name "reload") (%host-call "rlm.reload" (%hash))]
             [else
              (error 'session-info (string-append "unknown section " (to-string name)
                                    "; expected one of id, cwd, artifact-dir, model, settings,"
                                    " usage, skills-unavailable, cell, models, effort, step-budget,"
                                    " name, reload"))]))])
    (cond
      [(and (equal? section "name") (not value))
       (error 'session-info "the name section takes the new name")]
      [(and value (not (member section (list "effort" "step-budget" "name"))))
       (error 'session-info "only the effort, step-budget and name sections take a value")]
      [(and session-id (not (equal? section "name")))
       (error 'session-info "session-id: says whom the name section renames")]
      [(and (or query limit) (not (equal? section "models")))
       (error 'session-info "query: and limit: read the \"models\" section")]
      [section (part section)]
      [else
       (map (lambda (name) (cons (string->symbol name) (part name)))
            (list "id" "cwd" "artifact-dir" "model" "settings" "usage" "skills-unavailable"))])))

;; The functions `session-info` replaced, kept callable for one release as
;; deprecated aliases (`deprecated/aliases.txt`); the next release deletes
;; them.
(define (cell-id)
  (%deprecated "cell-id")
  (session-info "cell"))

(define/kw (rlm-find-models [query ""] limit: [limit 8])
  (%deprecated "rlm-find-models")
  (session-info "models" query: query limit: limit))

(define (model-set-effort level)
  (%deprecated "model-set-effort")
  (session-info "effort" level))

(define/kw (rlm-rename new-name session-id: [session-id #f])
  (%deprecated "rlm-rename")
  (session-info "name" new-name session-id: session-id))

(define (rlm-reload)
  (%deprecated "rlm-reload")
  (session-info "reload"))
"#;

/// How long a stopped cell waits for the host to take back the question it
/// had open.
const WITHDRAW_WAIT: std::time::Duration = std::time::Duration::from_secs(2);

/// How long the end of a session's lifetime waits for the cell on the engine
/// to leave it, before the host shuts the session's runtime down. Longer than
/// every bounded wait a stopped cell may still make on that runtime (a
/// command's kill, a withdrawn question), so only a cell inside a call that
/// does not observe its stop is given up on, and every end of such a session
/// pays this.
const CELL_LEAVE_WAIT: std::time::Duration = std::time::Duration::from_secs(3);

/// How many spare engines the process keeps: one for a process that runs a
/// single session, more for one that hosts many
/// ([`keep_spare_scheme_kernels`]).
static SPARE_TARGET: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(1);

/// Whether a session has taken an engine yet. Until one has, the process
/// keeps a single spare whatever its target: a session created right after
/// the process started must not compete with a pool being built.
static FIRST_TAKEN: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// How many spares the process holds right now: its target once a session
/// has started, one before that.
fn spare_goal() -> usize {
    use std::sync::atomic::Ordering;
    let target = SPARE_TARGET.load(Ordering::SeqCst);
    if FIRST_TAKEN.load(Ordering::SeqCst) {
        target
    } else {
        target.min(1)
    }
}

/// Keep `target` spare engines once the first session has started (one
/// until then), and start building. A daemon that hosts sessions calls this
/// once at boot: several sessions starting together (a parent's fan-out of
/// children) each take a built engine instead of building their own.
pub fn keep_spare_scheme_kernels(target: usize) {
    SPARE_TARGET.store(target, std::sync::atomic::Ordering::SeqCst);
    prewarm_scheme_kernel();
}

/// How many spare engines are built and waiting: the observable "a new
/// session's kernel will not pay for an engine build" signal.
#[must_use]
pub fn spare_scheme_kernels() -> usize {
    chez::kernel::spares()
}

/// Build spare engines in the background until the process holds its
/// target, so the next session's kernel starts without paying for the
/// build. The builds run on their own thread, which belongs to the process:
/// no session waits on it, and a session that ends does not take it down.
pub fn prewarm_scheme_kernel() {
    chez::kernel::prewarm();
}

/// What a session gives its Scheme kernel: the same wiring its Python
/// kernel's provisioner got. The default is a kernel with no host requests,
/// no shell settings, and cells that run to their end.
#[derive(Default)]
pub struct SchemeKernelOptions {
    /// Answers `(%host-request type payload)`.
    pub host_handlers: HostRequestHandlers,
    /// The session's working directory: where relative paths in host
    /// functions resolve and commands run.
    pub cwd: PathBuf,
    /// Whether `(bash ...)` commands run on the built-in shell or on a
    /// shell process (the `shell` setting).
    pub shell: crate::platform::KernelShell,
    /// The session's resolved shell process for `(bash ...)`; `None` uses
    /// the platform's default one.
    pub shell_path: Option<PathBuf>,
    /// Shell text run before every `(bash ...)` command (the
    /// `shellCommandPrefix` setting).
    pub command_prefix: Option<String>,
    /// The session's agent directory: exported to commands as
    /// `PRIME_AGENT_CODING_AGENT_DIR`, where MCP servers' stored credentials
    /// are read (`auth.json`), and where the post-edit checks keep what they
    /// learn. Without it those credentials are unavailable and the checks
    /// keep nothing.
    pub agent_dir: Option<PathBuf>,
    /// More environment for commands, on top of the session's own.
    pub env: Vec<(String, String)>,
    /// The session's id, as `(session-info "id")` returns it.
    pub session_id: Option<String>,
    /// A saved session's artifact directory: its name is the durable session
    /// id commands see as `RLM_SESSION_ID`, and the directory itself is
    /// `RLM_SESSION_DIR`. `None` for a session that is not saved.
    pub artifact_dir: Option<PathBuf>,
    /// When a long cell moves to the background instead of holding its call
    /// (see [`cell`]). The default runs every cell to its end.
    pub cell_window: CellWindow,
    /// Hears each cell that moves to the background, and how it ends.
    pub on_background_cell: Option<BackgroundCellObserver>,
    /// Hears each `job-wait until:` wait a cell makes, and how it ends.
    pub on_cell_wait: Option<CellWaitObserver>,
    /// Hears each `api-help` call a cell makes, searches included.
    pub on_reference_lookup: Option<ReferenceLookupObserver>,
    /// Hears each deprecated name the kernel tells its one-time notice for.
    pub on_deprecated_name: Option<DeprecatedNameObserver>,
    /// The most steps of Scheme computation one cell may take before it is
    /// stopped (the `kernelCellStepBudget` setting): `None` for the default
    /// (500 billion steps), `Some(0)` for no budget. A cell can change it for
    /// the session with `session-info "step-budget"`.
    pub cell_step_budget: Option<u64>,
    /// Hears each cell its step budget stops, and each change of the budget.
    pub on_step_budget: Option<StepBudgetObserver>,
    /// The source lines a failed command a cell waited for gets on the
    /// cell's result. The default attaches none.
    pub error_context: crate::kernel::error_context::ErrorContext,
    /// Names the session's skills, whose Scheme source the kernel loads at
    /// its start and after each reload (see [`skills`]).
    pub skill_sources: Option<skills::SkillSourcesProvider>,
    /// Told which skills' Scheme source failed to load.
    pub on_unavailable_skills: Option<skills::UnavailableSchemeSkillsCallback>,
    /// The skills the session's model sees, whose reads, writes and calls
    /// the reuse ledger counts ([`crate::reuse`]). Counted only with
    /// `agent_dir` and `session_id` set.
    pub visible_skills: Option<crate::reuse::VisibleSkills>,
    /// Fires each time the kernel's last live background job settles (a
    /// shell command or a cell that outlived its call), so the session can
    /// run what was waiting for it.
    pub on_background_work_settled: Option<crate::kernel::shared::BackgroundWorkSettledCallback>,
    /// The session's cap on a cell's output, which follows the context the
    /// session has left. It applies only where cut output is kept (a saved
    /// session's spill store); the default never tightens the cap.
    pub output_budget: crate::kernel::spill::OutputBudget,
    /// Hears how each start of the kernel went.
    pub on_started: Option<KernelStartObserver>,
    /// Called when a kernel that stays in use is released and its cells'
    /// definitions go with it (see [`SchemeKernelProvisioner::release`]), so
    /// the session can tell the model.
    pub on_state_lost: Option<Arc<dyn Fn() + Send + Sync>>,
    /// Asked before every host request reaches its handler and at the entry
    /// of every side-effecting native (`crate::kernel::call_policy`); `None`
    /// admits every call.
    pub call_policy: Option<Arc<dyn crate::kernel::call_policy::CallPolicy>>,
    /// Tests only: cells get `(test-host-request type payload)`, the host
    /// bridge's own request (`HOST_BRIDGE`), which no cell reaches
    /// otherwise, for the tests of the bridge and of what answers it. A
    /// debug build's session also gets it when its launch environment sets
    /// `PRIME_AGENT_TEST_HOST_REQUEST_SEAM=1` (the lifecycle checks).
    #[cfg(debug_assertions)]
    pub(crate) host_request_seam: bool,
}

/// How one start of a session's kernel went.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct KernelStart {
    pub succeeded: bool,
    /// From the first `ensure` that found no kernel to the engine being ready.
    pub took: std::time::Duration,
}

/// Hears each start of a session's kernel (the session's start counters).
pub type KernelStartObserver = Arc<dyn Fn(KernelStart) + Send + Sync>;

/// Hears each deprecated name a session's kernel tells its one-time notice
/// for, once per kernel and name (`deprecated`): an alias's own name
/// (`cell-status`). Always a name from the kernel's own fixed list, never a
/// cell's text.
pub type DeprecatedNameObserver = Arc<dyn Fn(&str) + Send + Sync>;

/// A session's settings as its cells and host functions read them.
pub(crate) struct SessionEnvironment {
    pub(crate) cwd: PathBuf,
    pub(crate) shell: crate::platform::KernelShell,
    pub(crate) shell_path: Option<PathBuf>,
    pub(crate) command_prefix: Option<String>,
    /// What every command gets on top of the process's own environment.
    pub(crate) env: Vec<(String, String)>,
    pub(crate) session_id: Option<String>,
    pub(crate) artifact_dir: Option<PathBuf>,
    pub(crate) cell_window: CellWindow,
    pub(crate) on_background_cell: Option<BackgroundCellObserver>,
    pub(crate) on_cell_wait: Option<CellWaitObserver>,
    pub(crate) on_reference_lookup: Option<ReferenceLookupObserver>,
    pub(crate) on_deprecated_name: Option<DeprecatedNameObserver>,
    /// The step limit cells start with, until a cell changes it
    /// (`u64::MAX`: none).
    pub(crate) cell_step_limit: u64,
    pub(crate) on_step_budget: Option<StepBudgetObserver>,
    pub(crate) agent_dir: Option<PathBuf>,
    pub(crate) error_context: crate::kernel::error_context::ErrorContext,
    pub(crate) background: session::BackgroundWork,
    pub(crate) output_budget: crate::kernel::spill::OutputBudget,
    pub(crate) visible_skills: Option<crate::reuse::VisibleSkills>,
    /// Records this session's uses of stored entries; `None` without an
    /// agent dir or a session id.
    pub(crate) reuse: Option<crate::reuse::Recorder>,
    /// What the session's calls are asked about before they run.
    pub(crate) admission: crate::kernel::call_policy::Admission,
    /// [`SchemeKernelOptions::host_request_seam`].
    #[cfg(debug_assertions)]
    pub(crate) host_request_seam: bool,
}

/// One session's engine and the cells it runs.
struct SessionEngine {
    /// The session's Chez kernel: the thread its cells run on.
    kernel: chez::kernel::ChezKernel,
    /// The running cell's stop signal, for host functions that block.
    cell: native::CellSignal,
    /// Held by the cell on the engine, from its start to its end: the engine
    /// runs one cell at a time.
    turn: Arc<tokio::sync::Mutex<()>>,
    cells: Arc<cell::Cells>,
    /// The session's shell commands: told of each cell on the engine, and
    /// killed with the kernel.
    jobs: native::BashJobs,
    /// The session's skill sources, loaded again after a reload.
    skills: skills::SkillLoader,
    /// The session's MCP namespaces, whose waiting changes load before each
    /// cell.
    mcp_namespaces: Arc<mcp::Namespaces>,
}

/// A session's running Scheme kernel.
pub struct SchemeKernel {
    session: Arc<SessionEngine>,
}

impl KernelExecutor for SchemeKernel {
    fn execute<'a>(
        &self,
        code: &str,
        options: KernelExecuteOptions<'a>,
    ) -> Pin<Box<dyn Future<Output = anyhow::Result<ExecuteResult>> + Send + 'a>> {
        Box::pin(cell::execute(
            Arc::clone(&self.session),
            code.to_string(),
            options,
        ))
    }
}

struct ProvisionerState {
    handlers: HostRequestHandlers,
    environment: Arc<SessionEnvironment>,
    /// The session's MCP client: its connections outlive a cell and end
    /// with `kill`.
    mcp: Arc<mcp::Registry>,
    /// The kernel's rizin sessions: they outlive a cell and end with `kill`
    /// and with the session's lifetime.
    rizin: Arc<rizin::Registry>,
    skill_sources: Option<skills::SkillSourcesProvider>,
    on_unavailable_skills: Option<skills::UnavailableSchemeSkillsCallback>,
    on_started: Option<KernelStartObserver>,
    on_state_lost: Option<Arc<dyn Fn() + Send + Sync>>,
    /// The session's engine once started. Held only to read or fill the
    /// slot, never across a start: a read of the kernel's activity (the
    /// dock's `list_kernel_bash`) answers at once while a
    /// start is in flight, as of a kernel that is not running yet.
    session: tokio::sync::Mutex<Option<Arc<SessionEngine>>>,
    /// Held for the whole of a start, and by `kill`: concurrent `ensure`
    /// calls make one startup, and a kill waits for a start in flight so
    /// the kernel it started is the one stopped.
    starting: tokio::sync::Mutex<()>,
}

impl ProvisionerState {
    /// What the session's kernel is built from ([`build`]). Called from
    /// within the session's runtime, on the session's own thread.
    fn build_inputs(&self) -> BuildInputs {
        let mut handlers = self.handlers.clone();
        let skills = skills::SkillLoader::new(
            self.skill_sources.clone(),
            self.on_unavailable_skills.clone(),
            &mut handlers,
            self.environment.reuse.clone(),
        );
        BuildInputs {
            handlers,
            native_handlers: self.handlers.clone(),
            mcp: Arc::clone(&self.mcp),
            rizin: Arc::clone(&self.rizin),
            environment: Arc::clone(&self.environment),
            skills,
            runtime: tokio::runtime::Handle::current(),
            // Read here, on the session's own thread.
            // Debug builds only: a session's launch environment is its user's, and no
            // shipped binary may hold a function a cell cannot be stopped in.
            #[cfg(debug_assertions)]
            blocking_seam: pa_types::session_scope::var(limits::BLOCKING_SEAM_ENV)
                .is_ok_and(|set| set == "1"),
            #[cfg(debug_assertions)]
            host_request_seam: self.environment.host_request_seam
                || pa_types::session_scope::var(limits::HOST_REQUEST_SEAM_ENV)
                    .is_ok_and(|set| set == "1"),
        }
    }
}

/// Owns one session's Scheme kernel: started on the first `ensure` from the
/// process's spare engine (or built on the spot), reused afterwards, and
/// dropped by `kill`.
pub struct SchemeKernelProvisioner {
    state: Arc<ProvisionerState>,
}

impl SchemeKernelProvisioner {
    /// A provisioner whose kernel answers `(%host-request ...)` from `handlers`
    /// and works in `cwd`, with every other option at its default.
    #[must_use]
    pub fn new(handlers: HostRequestHandlers, cwd: impl Into<PathBuf>) -> Self {
        Self::with_options(SchemeKernelOptions {
            host_handlers: handlers,
            cwd: cwd.into(),
            ..SchemeKernelOptions::default()
        })
    }

    /// [`Self::new`] with `(test-host-request type payload)` for its cells
    /// ([`SchemeKernelOptions::host_request_seam`]).
    #[cfg(test)]
    pub(crate) fn with_host_request_seam(
        handlers: HostRequestHandlers,
        cwd: impl Into<PathBuf>,
    ) -> Self {
        Self::with_options(SchemeKernelOptions {
            host_handlers: handlers,
            cwd: cwd.into(),
            host_request_seam: true,
            ..SchemeKernelOptions::default()
        })
    }

    /// A provisioner for a session's kernel, wired as `options` say.
    #[must_use]
    pub fn with_options(options: SchemeKernelOptions) -> Self {
        // As the Python kernel's environment: the agent directory, and the
        // saved session's id and directories. The id is always set, so a
        // session that is not saved never inherits the one of a session it
        // was started from.
        let mut env = vec![(
            "RLM_SESSION_ID".to_string(),
            options
                .artifact_dir
                .as_deref()
                .and_then(std::path::Path::file_name)
                .map_or_default(|id| id.to_string_lossy().into_owned()),
        )];
        for (name, path) in [
            ("PRIME_AGENT_CODING_AGENT_DIR", options.agent_dir.clone()),
            ("RLM_SESSION_DIR", options.artifact_dir.clone()),
            (
                "RLM_HARNESS_STATE_DIR",
                crate::refinement::get_local_harness_state_dir(options.artifact_dir.as_deref()),
            ),
        ] {
            if let Some(path) = path {
                env.push((name.to_string(), path.to_string_lossy().into_owned()));
            }
        }
        env.extend(options.env);
        let admission = crate::kernel::call_policy::Admission(options.call_policy);
        let mcp = Arc::new(mcp::Registry::new(
            options.host_handlers.clone().gated(&admission),
        ));
        if let Some(agent_dir) = &options.agent_dir {
            mcp.set_agent_dir(agent_dir.clone());
        }
        let reuse = options
            .agent_dir
            .as_deref()
            .zip(options.session_id.as_deref())
            .map(|(agent_dir, session)| {
                crate::reuse::Recorder::new(agent_dir, session, &options.cwd)
            });
        let mut handlers = options.host_handlers;
        if let Some((recorder, skills)) = reuse.as_ref().zip(options.visible_skills.as_ref()) {
            native::watch_skill_files(&mut handlers, recorder, skills);
        }
        // Every request the kernel sends, a cell's or its own, passes the
        // policy: no handler is reached around it.
        let handlers = handlers.gated(&admission);
        let environment = Arc::new(SessionEnvironment {
            cwd: options.cwd,
            shell: options.shell,
            shell_path: options.shell_path,
            command_prefix: options.command_prefix,
            env,
            session_id: options.session_id,
            artifact_dir: options.artifact_dir,
            cell_window: options.cell_window,
            on_background_cell: options.on_background_cell,
            on_cell_wait: options.on_cell_wait,
            on_reference_lookup: options.on_reference_lookup,
            on_deprecated_name: options.on_deprecated_name,
            cell_step_limit: limits::step_limit(
                options
                    .cell_step_budget
                    .unwrap_or(limits::DEFAULT_CELL_STEP_BUDGET),
            ),
            on_step_budget: options.on_step_budget,
            agent_dir: options.agent_dir,
            error_context: options.error_context,
            background: session::BackgroundWork::new(options.on_background_work_settled),
            output_budget: options.output_budget,
            visible_skills: options.visible_skills,
            reuse,
            admission,
            #[cfg(debug_assertions)]
            host_request_seam: options.host_request_seam,
        });
        SchemeKernelProvisioner {
            state: Arc::new(ProvisionerState {
                mcp,
                rizin: Arc::new(rizin::Registry::new(handlers.clone(), &environment)),
                skill_sources: options.skill_sources,
                on_unavailable_skills: options.on_unavailable_skills,
                on_started: options.on_started,
                on_state_lost: options.on_state_lost,
                handlers,
                environment,
                session: tokio::sync::Mutex::new(None),
                starting: tokio::sync::Mutex::new(()),
            }),
        }
    }
}

impl SchemeKernelProvisioner {
    /// Read stored MCP credentials from `agent_dir`'s `auth.json`, for a
    /// provisioner made without [`SchemeKernelOptions::agent_dir`]. Without
    /// either, an MCP server that needs a stored credential reports it as
    /// unavailable.
    #[must_use]
    pub fn with_agent_dir(self, agent_dir: impl Into<PathBuf>) -> Self {
        self.state.mcp.set_agent_dir(agent_dir.into());
        self
    }

    /// Open each of `servers` and list its tools, each bounded by
    /// `per_server_timeout_ms`: one `{server, tools, error}` per server, as
    /// the Python kernel manager's `mcp_tool_listing` answered. It needs no
    /// started kernel, and a cell that calls a server meanwhile joins the
    /// open in flight: this is what settles a session's MCP servers in the
    /// background.
    pub async fn mcp_tool_listing(
        &self,
        servers: &[String],
        per_server_timeout_ms: u64,
    ) -> Vec<Value> {
        self.state
            .mcp
            .tool_listing(servers, per_server_timeout_ms)
            .await
    }
}

impl KernelProvisioner for SchemeKernelProvisioner {
    fn ensure(
        &self,
        _on_progress: Option<BootstrapProgressHandler>,
        signal: Option<AbortSignal>,
    ) -> Pin<Box<dyn Future<Output = anyhow::Result<Box<dyn KernelExecutor>>> + Send>> {
        let state = Arc::clone(&self.state);
        Box::pin(async move {
            if signal.as_ref().is_some_and(AbortSignal::is_cancelled) {
                return Err(anyhow!("Kernel start aborted"));
            }
            let _starting = state.starting.lock().await;
            if let Some(session) = state.session.lock().await.clone() {
                return Ok(Box::new(SchemeKernel { session }) as Box<dyn KernelExecutor>);
            }
            // The learned window's stored state loads while the engine starts.
            state.environment.cell_window.prime();
            let inputs = state.build_inputs();
            let starting = std::time::Instant::now();
            let started =
                chez::kernel::start(&chez::kernel::SPARES, move |engine| build(engine, inputs))
                    .await
                    .map(|(built, kernel)| built.into_session(kernel));
            if let Some(on_started) = &state.on_started {
                on_started(KernelStart {
                    succeeded: started.is_ok(),
                    took: starting.elapsed(),
                });
            }
            let session = started?;
            // A hosted session's lifetime can end without `kill` (its host
            // stops serving it and shuts its runtime down): the cell on the
            // engine and the session's commands stop with it all the same.
            if let Some(scope) = pa_types::session_scope::current() {
                // Weakly: a kernel released before then is not kept for it
                // (a cell still on its engine keeps it, and is waited for).
                let ending = Arc::downgrade(&session);
                let disassembling = Arc::downgrade(&state.rizin);
                scope.at_end(Box::new(move || {
                    let ending = ending.upgrade();
                    let leaving = ending.as_ref().is_some_and(|ending| {
                        // The commands first: a cell stopped before them
                        // would kill the command it waits for, and that
                        // command's end would unlist it as ended rather
                        // than lost with its kernel.
                        ending.jobs.kill_all();
                        ending.cells.end()
                    });
                    // No rizin, and nothing it debugs, outlives the session.
                    if let Some(disassembling) = disassembling.upgrade() {
                        disassembling.shutdown();
                    }
                    // The stopped cell's thread still waits on the session's
                    // runtime (for the command it kills, for a question it
                    // withdraws), and a wait on a runtime that is shut down
                    // under it panics. The host shuts the runtime down when
                    // this returns: not before the cell's thread is done with
                    // it. The engine's turn is held by exactly that thread.
                    if let (true, Some(ending)) = (leaving, ending) {
                        let until = std::time::Instant::now() + CELL_LEAVE_WAIT;
                        while ending.turn.try_lock().is_err() && std::time::Instant::now() < until {
                            std::thread::sleep(std::time::Duration::from_millis(5));
                        }
                    }
                }));
            }
            *state.session.lock().await = Some(Arc::clone(&session));
            // The spare is spent: build the next session's.
            prewarm_scheme_kernel();
            Ok(Box::new(SchemeKernel { session }) as Box<dyn KernelExecutor>)
        })
    }

    fn kill(&self) -> Pin<Box<dyn Future<Output = ()> + Send>> {
        let state = Arc::clone(&self.state);
        Box::pin(async move {
            // A cell still running holds its own reference: interrupt it so
            // the dropped engine stops instead of running on unobserved.
            let _starting = state.starting.lock().await;
            let stopped = state.session.lock().await.take();
            if let Some(session) = stopped {
                // The commands before the cell, so they stay listed as
                // lost with this kernel (see the session's end above).
                session.jobs.kill_all();
                session.cells.kill();
            }
            state.mcp.shutdown().await;
            state.rizin.shutdown();
        })
    }
}

/// What a session's kernel is built from, gathered on the session's own
/// thread and handed to the thread that builds the engine.
struct BuildInputs {
    /// Answers `(%host-request ...)`, the skill loader's reload wrapped in.
    handlers: HostRequestHandlers,
    /// What the native functions ask.
    native_handlers: HostRequestHandlers,
    mcp: Arc<mcp::Registry>,
    rizin: Arc<rizin::Registry>,
    environment: Arc<SessionEnvironment>,
    skills: skills::SkillLoader,
    runtime: tokio::runtime::Handle,
    #[cfg(debug_assertions)]
    blocking_seam: bool,
    /// [`SchemeKernelOptions::host_request_seam`], or its launch variable.
    #[cfg(debug_assertions)]
    host_request_seam: bool,
}

/// A session's kernel as [`build`] leaves it, before it is a session.
struct Built {
    mcp_namespaces: Arc<mcp::Namespaces>,
    cell: native::CellSignal,
    cells: Arc<cell::Cells>,
    jobs: native::BashJobs,
    skills: skills::SkillLoader,
}

impl Built {
    fn into_session(self, kernel: chez::kernel::ChezKernel) -> Arc<SessionEngine> {
        Arc::new(SessionEngine {
            kernel,
            cell: self.cell,
            turn: Arc::new(tokio::sync::Mutex::new(())),
            cells: self.cells,
            jobs: self.jobs,
            skills: self.skills,
            mcp_namespaces: self.mcp_namespaces,
        })
    }
}

/// Define the kernel in `engine`, in its load order: the host bridge, the
/// session's values, the call contracts, the cell API, the host API, the
/// native tools, MCP, rizin, the job verbs, the skills, and
/// `session-info`. Runs on the thread that runs the engine's cells, within
/// the session's runtime.
fn build(engine: &mut dyn engine::KernelEngine, inputs: BuildInputs) -> anyhow::Result<Built> {
    let BuildInputs {
        handlers,
        native_handlers,
        mcp,
        rizin,
        environment,
        skills,
        runtime,
        #[cfg(debug_assertions)]
        blocking_seam,
        #[cfg(debug_assertions)]
        host_request_seam,
    } = inputs;
    let cells = cell::Cells::new(
        Arc::clone(&environment),
        handlers.clone(),
        engine.interrupter(),
        engine.step_budget(),
    );
    define_host_request(engine, handlers, environment.admission.clone(), runtime);
    #[cfg(debug_assertions)]
    if blocking_seam {
        engine.define_primitive(
            "test-block",
            engine::Arity::Exactly(1),
            Arc::new(|arguments| {
                let marker = std::path::PathBuf::from(arguments.text(0)?);
                // The marker appears from inside the native call: whoever sees it
                // knows no interrupt can reach this cell any more.
                if std::fs::write(&marker, "blocked").is_ok() {
                    while marker.exists() {
                        std::thread::sleep(std::time::Duration::from_millis(20));
                    }
                }
                Ok(engine::Reply::Void)
            }),
        );
    }
    engine.define_text("%session-cwd", Some(&environment.cwd.to_string_lossy()));
    engine.define_text("%session-id", environment.session_id.as_deref());
    engine.define_text(
        "%session-artifact-dir",
        environment
            .artifact_dir
            .as_deref()
            .map(|dir| dir.to_string_lossy())
            .as_deref(),
    );
    let refusals = contracts::Refusals::new(&native_handlers);
    engine
        .define_contracts(refusals.clone())
        .map_err(|error| anyhow!("{error}"))?;
    // Scheme's own `error` writes a message as data, escaping its quotes,
    // backslashes and line breaks; this raises a built message, or a
    // host's refusal, as it is. Defined before the host bridge, which
    // raises with it.
    native::define_raise(engine, "%raise");
    engine
        .load(LANGUAGE)
        .map_err(|error| anyhow!("the kernel's language functions failed to load: {error}"))?;
    engine
        .load(HOST_BRIDGE)
        .map_err(|error| anyhow!("the Scheme host bridge failed to load: {error}"))?;
    #[cfg(debug_assertions)]
    if host_request_seam {
        engine
            .load("(define (test-host-request type payload) (%host-request type payload))")
            .map_err(|error| anyhow!("the host request seam failed to load: {error}"))?;
    }
    deprecated::register(engine, environment.on_deprecated_name.clone())?;
    cell::register(engine, &cells)?;
    native::register_session_tools(engine, &native_handlers, &environment);
    let cell = native::CellSignal::default();
    let admission = &environment.admission;
    host_api::load(engine)?;
    api_help::register(engine, environment.on_reference_lookup.clone())?;
    let jobs = native::register(
        engine,
        environment.cwd.clone(),
        Arc::clone(&cell),
        native_handlers,
        environment.agent_dir.clone(),
        &environment,
        refusals.clone(),
    )?;
    let mcp_namespaces = mcp.namespaces();
    mcp::register(engine, mcp, Arc::clone(&cell), refusals, admission)?;
    rizin::register(engine, rizin, Arc::clone(&cell), admission)?;
    jobs::load(engine)?;
    engine
        .load(logic::KANREN)
        .map_err(|error| anyhow!("miniKanren failed to load: {error}"))?;
    skills.start(engine);
    engine
        .load(SESSION_INFO)
        .map_err(|error| anyhow!("session-info failed to load: {error}"))?;
    Ok(Built {
        mcp_namespaces,
        cell,
        cells,
        jobs,
        skills,
    })
}

/// Define `(%host-request-json type payload-json)`: the one primitive every
/// host request goes through. It answers `rlm.end_turn` itself and asks the
/// session's `handlers` everything else, waiting on `runtime` for the
/// answer until the running cell is stopped.
fn define_host_request(
    engine: &mut dyn engine::KernelEngine,
    handlers: HostRequestHandlers,
    admission: crate::kernel::call_policy::Admission,
    runtime: tokio::runtime::Handle,
) {
    engine.define_primitive(
        "%host-request-json",
        engine::Arity::Exactly(2),
        Arc::new(move |arguments| {
            let request_type = arguments.text(0)?;
            let payload = arguments.text(1)?;
            let running = cell::current();
            let reply = match (
                request_type == END_TURN_REQUEST_TYPE,
                handlers.get(request_type),
                serde_json::from_str::<Value>(payload),
            ) {
                // The kernel's own answer, as the Python kernel's
                // manager gave it: the running cell is marked,
                // and its result ends the turn.
                // The one request answered here rather than by a handler
                // asks the policy here.
                (true, _, payload) => match admission
                    .admit(CallKind::HostRequest {
                        kind: END_TURN_REQUEST_TYPE,
                        payload: payload.as_ref().unwrap_or(&Value::Null),
                    })
                    .and_then(|()| {
                        running.ok_or_else(|| {
                            anyhow!("rlm.end_turn has no running cell to end the turn for")
                        })
                    })
                    .and_then(|cell| cell.end_turn())
                {
                    Ok(value) => json!({ "value": value }),
                    Err(error) => json!({ "error": format!("{error:#}") }),
                },
                (false, None, _) => {
                    json!({ "error": format!("unknown host request: {request_type}") })
                }
                (false, Some(_), Err(error)) => {
                    json!({ "error": format!("{request_type}: payload is not JSON: {error}") })
                }
                (false, Some(handler), Ok(data)) => {
                    // The engine cannot interrupt this wait: it
                    // ends with the cell's signal instead, and
                    // dropping the request withdraws it.
                    let stopped = running.as_ref().map(cell::CellHandle::signal);
                    let question = (request_type == "question.ask")
                        .then(|| data.get("id").cloned())
                        .flatten();
                    // A question waits for the user inside the
                    // turn: the cell's yield window stops meanwhile.
                    if let (Some(_), Some(cell)) = (&question, &running) {
                        cell.hold(None);
                    }
                    let answered = runtime.block_on(async {
                        let request = handler(HostRequestPayload { data });
                        match &stopped {
                            Some(stopped) => tokio::select! {
                                answer = request => Some(answer),
                                () = stopped.cancelled() => None,
                            },
                            None => Some(request.await),
                        }
                    });
                    if let (Some(_), Some(cell)) = (&question, &running) {
                        cell.release();
                    }
                    match answered {
                        Some(Ok(value)) => json!({ "value": value }),
                        Some(Err(error)) => json!({ "error": format!("{error:#}") }),
                        None => {
                            // An open question must leave the
                            // user's terminal with its cell.
                            if let (Some(id), Some(cancel)) =
                                (question, handlers.get("question.cancel"))
                            {
                                // Bounded: the cell is being
                                // stopped and must leave the
                                // engine whatever the host does.
                                let withdrawn = runtime.block_on(tokio::time::timeout(
                                    WITHDRAW_WAIT,
                                    cancel(HostRequestPayload {
                                        data: json!({ "type": "question.cancel", "id": id }),
                                    }),
                                ));
                                match withdrawn {
                                    Ok(Ok(_)) => {}
                                    Ok(Err(error)) => {
                                        tracing::warn!("the host refused question.cancel: {error:#}");
                                    }
                                    Err(_) => {
                                        tracing::warn!("the host did not answer question.cancel in time");
                                    }
                                }
                            }
                            json!({ "error": format!("{request_type}: the cell was stopped while it waited") })
                        }
                    }
                }
            };
            Ok(engine::Reply::Text(reply.to_string()))
        }),
    );
}

#[cfg(test)]
mod tests {

    use std::sync::Mutex;

    use super::*;
    use crate::kernel::shared::host_handler;
    use crate::tools::kernel_cell::ExecuteStatus;

    fn options(
        signal: Option<AbortSignal>,
        timeout_ms: Option<u64>,
    ) -> KernelExecuteOptions<'static> {
        KernelExecuteOptions {
            signal,
            timeout_ms,
            on_stream: None,
            on_late_sent_agent_message: None,
            tool_call_id: None,
        }
    }

    /// What a cell answered, for whole-value comparison.
    fn answer(result: ExecuteResult) -> (ExecuteStatus, String, Option<String>, Option<String>) {
        (
            result.status,
            result.stdout,
            result.result,
            result.error.map(|error| error.ename),
        )
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn definitions_persist_in_their_session_and_output_is_captured() {
        let first = SchemeKernelProvisioner::new(HostRequestHandlers::new(), "/");
        let other = SchemeKernelProvisioner::new(HostRequestHandlers::new(), "/");
        let kernel = first.ensure(None, None).await.unwrap();
        kernel
            .execute(
                "(define (area-of-square side) (* side side))",
                options(None, None),
            )
            .await
            .unwrap();
        let again = first.ensure(None, None).await.unwrap();
        let reused = again
            .execute(
                "(displayln \"squaring\") (area-of-square 12)",
                options(None, None),
            )
            .await
            .unwrap();
        let elsewhere = other
            .ensure(None, None)
            .await
            .unwrap()
            .execute("(area-of-square 12)", options(None, None))
            .await
            .unwrap();
        assert_eq!(
            (answer(reused), answer(elsewhere).0),
            (
                (
                    ExecuteStatus::Ok,
                    "squaring\n".to_string(),
                    Some("144".to_string()),
                    None
                ),
                ExecuteStatus::Error
            )
        );
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn host_requests_reach_the_session_handlers_and_their_errors_raise() {
        let mut handlers = HostRequestHandlers::new();
        handlers.register(
            "echo-upper",
            host_handler(|payload: HostRequestPayload| async move {
                let text = payload.data["text"].as_str().unwrap_or_default();
                Ok(json!({ "text": text.to_uppercase() }))
            }),
        );
        handlers.register(
            "always-fails",
            host_handler(
                |_payload: HostRequestPayload| async move { Err(anyhow!("the host refused")) },
            ),
        );
        let kernel = SchemeKernelProvisioner::with_host_request_seam(handlers, "/")
            .ensure(None, None)
            .await
            .unwrap();
        let echoed = kernel
            .execute(
                "(cdr (assq 'text (test-host-request \"echo-upper\" '((text . \"quiet\")))))",
                options(None, None),
            )
            .await
            .unwrap();
        let refused = kernel
            .execute(
                "(test-host-request \"always-fails\" '())",
                options(None, None),
            )
            .await
            .unwrap();
        assert_eq!(
            (
                answer(echoed),
                refused.status,
                refused
                    .error
                    .is_some_and(|error| error.evalue.contains("the host refused"))
            ),
            (
                (
                    ExecuteStatus::Ok,
                    String::new(),
                    Some("\"QUIET\"".to_string()),
                    None
                ),
                ExecuteStatus::Error,
                true
            )
        );
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn api_data_crosses_the_host_bridge_as_alists_and_null_as_the_symbol() {
        let mut handlers = HostRequestHandlers::new();
        handlers.register(
            "echo",
            host_handler(|payload: HostRequestPayload| async move {
                Ok(json!({
                    "sent": payload.data,
                    "back": {"b": null, "a": {}, "c": ["x", {"d": "y"}]},
                }))
            }),
        );
        let kernel = SchemeKernelProvisioner::with_host_request_seam(handlers, "/")
            .ensure(None, None)
            .await
            .unwrap();
        // A key given twice is sent with its first value (the one `assq`
        // finds), a symbol and a string of one text being one key; '() is an
        // array, a vector of rows too.
        let echoed = kernel
            .execute(
                "(test-host-request \"echo\" '((text . \"q\") (dup . \"first\") (\"dup\" . \"second\") \
                 (none . null) (items) (rows . #((\"a\" \"b\")))))",
                options(None, None),
            )
            .await
            .unwrap();
        assert_eq!(
            answer(echoed),
            (
                ExecuteStatus::Ok,
                String::new(),
                Some(
                    "((sent (text . \"q\") (dup . \"first\") (none . null) (items) (rows (\"a\" \"b\"))) \
                     (back (b . null) (a) (c \"x\" ((d . \"y\")))))"
                        .to_string()
                ),
                None
            )
        );
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn an_abort_or_timeout_stops_a_runaway_cell_and_the_kernel_stays_usable() {
        let kernel = SchemeKernelProvisioner::new(HostRequestHandlers::new(), "/")
            .ensure(None, None)
            .await
            .unwrap();
        let spin = "(define (spin n) (spin (+ n 1))) (displayln \"spinning\") (spin 0)";
        let signal = AbortSignal::new();
        let abort = signal.clone();
        // Aborted once the cell's whole line has reached its stream: the
        // cell is spinning by then, however slow the machine is.
        let printed = Mutex::new(String::new());
        let on_stream = move |text: &str, _stream: &'static str| {
            let mut printed = printed.lock().unwrap();
            printed.push_str(text);
            if printed.ends_with('\n') {
                abort.cancel();
            }
        };
        let aborted = kernel
            .execute(
                spin,
                KernelExecuteOptions {
                    signal: Some(signal),
                    timeout_ms: None,
                    on_stream: Some(&on_stream),
                    on_late_sent_agent_message: None,
                    tool_call_id: None,
                },
            )
            .await
            .unwrap();
        // This one prints nothing: what a cell printed before its limit
        // depends on how far it got in that time.
        let timed_out = kernel
            .execute("(spin 0)", options(None, Some(100)))
            .await
            .unwrap();
        let after = kernel
            .execute("(+ 1 2)", options(None, None))
            .await
            .unwrap();
        assert_eq!(
            (answer(aborted), answer(timed_out), answer(after)),
            (
                (ExecuteStatus::Aborted, "spinning\n".to_string(), None, None),
                (
                    ExecuteStatus::Error,
                    String::new(),
                    None,
                    Some("Timeout".to_string())
                ),
                (
                    ExecuteStatus::Ok,
                    String::new(),
                    Some("3".to_string()),
                    None
                )
            )
        );
    }

    /// A cell over its step budget stops with an error that names the
    /// budget, keeping what it printed; a cell that raises the budget with
    /// `session-info` runs a computation the old budget stopped to its end,
    /// and both are counted.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_cell_over_its_step_budget_stops_with_its_output_and_raising_it_lets_one_finish() {
        use crate::kernel::shared::StepBudgetFact;
        let facts = Arc::new(Mutex::new(Vec::new()));
        let seen = Arc::clone(&facts);
        let kernel = SchemeKernelProvisioner::with_options(SchemeKernelOptions {
            cwd: "/".into(),
            cell_step_budget: Some(20_000_000),
            on_step_budget: Some(Arc::new(move |fact| seen.lock().unwrap().push(fact))),
            ..SchemeKernelOptions::default()
        })
        .ensure(None, None)
        .await
        .unwrap();
        let count = "(let loop ([i 0]) (if (= i 30000000) i (loop (+ i 1))))";
        let spun = kernel
            .execute(
                "(displayln \"spinning\") (let spin () (spin))",
                options(None, None),
            )
            .await
            .unwrap();
        let raised = kernel
            .execute(
                &format!("(session-info \"step-budget\" 1000000000) {count}"),
                options(None, None),
            )
            .await
            .unwrap();
        let budget = kernel
            .execute(
                "(cdr (assq 'limit (session-info \"step-budget\")))",
                options(None, None),
            )
            .await
            .unwrap();
        let stopped_with = spun.error.as_ref().map(|error| error.evalue.clone());
        assert_eq!(
            (
                answer(spun),
                stopped_with,
                answer(raised),
                budget.result,
                facts.lock().unwrap().clone(),
            ),
            (
                (
                    ExecuteStatus::Error,
                    "spinning\n".to_string(),
                    None,
                    Some("SchemeError".to_string())
                ),
                Some(
                    "cell stopped: step budget of 20000000 steps exhausted (Scheme computation; \
                     waiting in kernel functions takes none). What it printed is kept. Raise the \
                     budget with (session-info \"step-budget\" steps), or make the work smaller."
                        .to_string()
                ),
                (
                    ExecuteStatus::Ok,
                    String::new(),
                    Some("30000000".to_string()),
                    None
                ),
                Some("1000000000".to_string()),
                vec![StepBudgetFact::Exhausted, StepBudgetFact::Changed],
            )
        );
    }

    /// Sessions running at the same time keep their own output and
    /// definitions: the failure mode of engines copied from one template.
    #[tokio::test(flavor = "multi_thread")]
    async fn concurrent_sessions_never_see_each_others_output_or_definitions() {
        let sessions = ["alpha", "beta", "gamma", "delta"].map(|name| {
            tokio::spawn(async move {
                let kernel = SchemeKernelProvisioner::new(HostRequestHandlers::new(), "/")
                    .ensure(None, None)
                    .await
                    .unwrap();
                let mut seen = Vec::new();
                for round in 0..50 {
                    let cell = format!("(define mine \"{name}{round}\") (display mine)");
                    seen.push(
                        kernel
                            .execute(&cell, options(None, None))
                            .await
                            .unwrap()
                            .stdout,
                    );
                }
                (name, seen)
            })
        });
        for session in sessions {
            let (name, seen) = session.await.unwrap();
            let own: Vec<String> = (0..50).map(|round| format!("{name}{round}")).collect();
            assert_eq!(seen, own);
        }
    }

    /// A daemon's boot keeps a spare engine, so a session's first cell takes
    /// a built one.
    #[test]
    fn a_daemon_keeps_a_spare_engine() {
        keep_spare_scheme_kernels(1);
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(120);
        while chez::kernel::spares() == 0 {
            assert!(
                std::time::Instant::now() < deadline,
                "no spare Chez engine was built"
            );
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
    }
}
