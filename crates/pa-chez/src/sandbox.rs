//! A session's confined environment and the cells run in it.

use std::ffi::c_char;

use crate::boot::{self, BootError};
use crate::cancel::{self, CancelToken};
use crate::ffi::{self, Ptr};
use crate::host::{self, HostFunction};
use crate::steps::{self, StepBudget};
use crate::thread::Activation;

/// Why a sandbox could not be built.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum SandboxError {
    /// Chez could not be booted.
    #[error(transparent)]
    Boot(#[from] BootError),
    /// A whitelisted or host function name is empty or contains whitespace.
    #[error("invalid Scheme name {0:?}")]
    InvalidName(String),
    /// Chez refused the environment (its condition text).
    #[error("could not build the sandbox: {0}")]
    Scheme(String),
}

/// One session's environment: a mutable copy of Chez's `scheme-environment` restricted to a
/// whitelist of names, plus the host functions bound into it. Code run in it reaches nothing
/// else: `#%name`, `($primitive name)`, `(import ...)`, `library`, `eval` against another
/// environment, `foreign-procedure`, and file and process primitives are all refused unless the
/// whitelist names them. Whitelist auxiliary keywords (`else`, `=>`, `_`, `...`) along with the
/// forms that use them. Whitelisting `eval`, `interpret`, `compile` or `top-level-value` is
/// safe: a cell runs with the sandbox as its interaction environment.
///
/// Chez never reclaims an environment, so dropping a sandbox clears every binding it can
/// assign (its definitions and its host procedures), which frees what they held.
#[derive(Debug)]
pub struct Sandbox {
    /// The environment, locked so it never moves.
    env: Ptr,
    /// Keeps the bound host functions registered while the sandbox can call them.
    _hosts: Vec<HostFunction>,
}

// SAFETY: the environment is a locked Scheme object; any active thread may use it, and
// `&mut self` on every use keeps uses from overlapping.
unsafe impl Send for Sandbox {}

/// How a cell ended.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CellOutcome {
    /// Every form ran; the written form (`write`) of the last form's values, separated by a
    /// space (empty for no forms or no values).
    Value(String),
    /// A form raised; Chez's text for the condition (`display-condition`). The forms before it
    /// took effect.
    Raised(String),
    /// The cell's [`CancelToken`] was cancelled while it ran.
    Cancelled,
    /// The process-wide heap cap ([`set_heap_cap`](crate::set_heap_cap)) was exceeded while
    /// the cell ran; the text says by how much.
    HeapCapExceeded(String),
    /// The cell took more steps than its [`StepBudget`] allowed: the budget's limit when it
    /// stopped. What it printed before is in the report.
    StepBudgetExhausted(u64),
}

/// A finished cell: how it ended and what it printed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CellReport {
    pub outcome: CellOutcome,
    /// What the cell wrote to `(current-output-port)`.
    pub output: String,
    /// What the cell wrote to `(current-error-port)`.
    pub error_output: String,
}

impl Sandbox {
    /// Builds a sandbox exposing the whitelisted names of Chez's `scheme-environment` (names
    /// Chez does not define are ignored) and `hosts`, each bound under its name.
    ///
    /// # Errors
    /// [`SandboxError::InvalidName`] for a name that is empty or contains whitespace,
    /// [`SandboxError::Scheme`] when Chez refuses the environment.
    pub fn new(
        _activation: &Activation,
        whitelist: &[&str],
        hosts: &[HostFunction],
    ) -> Result<Self, SandboxError> {
        let runtime = boot::runtime()?;
        let invalid = whitelist
            .iter()
            .copied()
            .chain(hosts.iter().map(HostFunction::name))
            .find(|name| name.is_empty() || name.contains(char::is_whitespace));
        if let Some(name) = invalid {
            return Err(SandboxError::InvalidName(name.to_owned()));
        }
        let mut spec = whitelist.join(" ");
        for host in hosts {
            spec.push('\n');
            spec.push_str(&host.index().to_string());
            spec.push(' ');
            spec.push_str(host.name());
        }
        // SAFETY: the activation proves this thread is active. The spec string is used by the
        // call it is passed to; the reply vector is read before anything else allocates.
        unsafe {
            let reply = ffi::Scall1(runtime.make_sandbox, scheme_string(&spec));
            let status = ffi::vector_element(reply, 0).and_then(|s| ffi::fixnum(s));
            let payload = ffi::vector_element(reply, 1);
            match (status, payload) {
                (Some(0), Some(env)) => {
                    ffi::Slock_object(env);
                    Ok(Self {
                        env,
                        _hosts: hosts.to_vec(),
                    })
                }
                (_, payload) => Err(SandboxError::Scheme(
                    payload
                        .and_then(|text| ffi::bytevector_text(text))
                        .unwrap_or_else(|| "the runtime returned no reason".to_owned()),
                )),
            }
        }
    }

    /// Runs `source` in the sandbox on the current thread: reads and evaluates its forms in
    /// order and returns how that ended with what the cell printed. The cell runs in timer
    /// slices and stops at the first slice boundary after `cancel` is cancelled, the heap
    /// cap is exceeded, or it has taken more steps than `steps` allows, whatever it runs then
    /// (a `dynamic-wind` thunk included: a stopped cell's `after` thunks do not run). Output
    /// ports are the cell's own; `(current-input-port)` is empty.
    ///
    /// # Panics
    /// When the runtime's reply is malformed, which is a bug in this crate.
    pub fn run_cell(
        &mut self,
        _activation: &Activation,
        source: &str,
        cancel: &CancelToken,
        steps: &StepBudget,
    ) -> CellReport {
        let runtime = boot::runtime().expect("a sandbox exists only once Chez booted");
        let running = cancel::Running::enter(cancel);
        let counting = steps::Running::enter(steps);
        // SAFETY: the activation proves this thread is active; `env` and the procedure are
        // locked, the source string is used by the call it is passed to, and the reply is
        // read before anything else allocates.
        let report = unsafe {
            let reply = ffi::Scall2(runtime.run_cell, self.env, scheme_string(source));
            let status = ffi::vector_element(reply, 0).and_then(|s| ffi::fixnum(s));
            let [text, output, error_output] = [1, 2, 3]
                .map(|i| ffi::vector_element(reply, i).and_then(|text| ffi::bytevector_text(text)));
            let (Some(status), Some(text), Some(output), Some(error_output)) =
                (status, text, output, error_output)
            else {
                panic!("pa-chez runtime returned a malformed cell reply");
            };
            let outcome = match status {
                0 => CellOutcome::Value(text),
                1 => CellOutcome::Raised(text),
                2 => CellOutcome::Cancelled,
                3 => CellOutcome::HeapCapExceeded(text),
                4 => CellOutcome::StepBudgetExhausted(steps.limit()),
                other => panic!("pa-chez runtime returned unknown cell status {other}"),
            };
            CellReport {
                outcome,
                output,
                error_output,
            }
        };
        drop(counting);
        drop(running);
        host::clear_reply();
        report
    }
}

impl Drop for Sandbox {
    fn drop(&mut self) {
        // A sandbox exists only after boot, so activation cannot fail here.
        let Ok(_activation) = Activation::enter() else {
            return;
        };
        let Ok(runtime) = boot::runtime() else {
            return;
        };
        // SAFETY: the thread is active; `env` and the procedure are locked. The runtime's
        // clear never raises. Unlocking lets the collector move or free the environment.
        unsafe {
            ffi::Scall1(runtime.clear_sandbox, self.env);
            ffi::Sunlock_object(self.env);
        }
    }
}

/// A fresh Scheme string holding `text`.
///
/// # Safety
/// The calling thread is active. The result is unlocked: use it before anything allocates.
unsafe fn scheme_string(text: &str) -> Ptr {
    let len = isize::try_from(text.len()).expect("a string is shorter than isize::MAX");
    // SAFETY: the caller is active; Chez copies the bytes into a new string.
    unsafe { ffi::Sstring_utf8(text.as_ptr().cast::<c_char>(), len) }
}
