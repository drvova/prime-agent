//! The process's one Chez Scheme instance: booted lazily, once, from the embedded boot files.

use std::ffi::{c_char, c_int, c_void, CStr};
use std::sync::OnceLock;

use crate::ffi::{self, Ptr};
use crate::{cancel, collection, heap, host, steps};

static PETITE_BOOT: &[u8] = include_bytes!(env!("PA_CHEZ_PETITE_BOOT"));
static SCHEME_BOOT: &[u8] = include_bytes!(env!("PA_CHEZ_SCHEME_BOOT"));

/// The runtime's source (`src/runtime.ss`), evaluated once at boot.
const RUNTIME_SOURCE: &str = include_str!("runtime.ss");

/// Why Chez could not be booted. Boot is attempted once per process; every later call reports
/// the same failure.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum BootError {
    /// The build embedded no boot files (a `PA_CHEZ_CHECK_ONLY=1` build cannot run Scheme).
    #[error("pa-chez was built without Chez Scheme boot files")]
    NoBootFiles,
    /// The runtime (`src/runtime.ss`) did not evaluate to the expected procedures.
    #[error("the pa-chez runtime did not load: {0}")]
    Runtime(String),
}

/// The runtime's procedures, locked so the collector never moves them.
pub(crate) struct Runtime {
    pub(crate) make_sandbox: Ptr,
    pub(crate) run_cell: Ptr,
    pub(crate) clear_sandbox: Ptr,
}

// SAFETY: the procedures are locked, immutable Scheme objects; any active thread may call them.
unsafe impl Send for Runtime {}
// SAFETY: as above; sharing a reference only hands out the same locked pointers.
unsafe impl Sync for Runtime {}

static BOOT: OnceLock<Result<Runtime, BootError>> = OnceLock::new();

/// The embedder's fatal-exit hook (`set_fatal_exit_hook`).
static FATAL_EXIT_HOOK: OnceLock<fn()> = OnceLock::new();

/// Boots Chez Scheme for this process if it is not booted yet (60–80 ms, about 20 MB), from
/// any thread. Idempotent and safe to call concurrently: one caller boots, the others wait for
/// it, and all see the same result.
///
/// Boot runs on a dedicated thread and leaves the calling thread inactive, so it can be called
/// off the critical path from a thread that never runs Scheme. Chez installs handlers for `SIGINT`, `SIGQUIT`, `SIGILL`,
/// `SIGFPE`, `SIGBUS`, `SIGSEGV` and ignores `SIGPIPE` while it boots; boot puts the
/// process's previous handlers back, so Rust's stack-overflow handler stays in force.
///
/// # Errors
/// [`BootError`] when the crate was built without boot files or the runtime did not load.
pub fn boot() -> Result<(), BootError> {
    runtime().map(|_| ())
}

/// Registers the hook Chez's fatal-error path calls (out of memory, an internal error Chez
/// cannot recover from) before the process aborts. The hook runs on the thread that hit the
/// fault, so an embedder can attribute the death to that thread's session. It must not
/// allocate much or enter Scheme; the process aborts when it returns.
///
/// # Errors
/// Returns the given hook back when one is already registered.
pub fn set_fatal_exit_hook(hook: fn()) -> Result<(), fn()> {
    FATAL_EXIT_HOOK.set(hook)
}

/// Chez's abnormal-exit callback (`Sscheme_init`).
unsafe extern "C" fn abnormal_exit() {
    if let Some(hook) = FATAL_EXIT_HOOK.get() {
        hook();
    }
    std::process::abort();
}

pub(crate) fn runtime() -> Result<&'static Runtime, BootError> {
    BOOT.get_or_init(|| {
        // Boot on a thread of its own that never runs Scheme again. The thread that builds the
        // heap becomes Chez's base thread, and every thread activated later starts from a
        // copy of its thread-local state (parameters, the timer handler): a cell running on it
        // would leak that state into threads activated meanwhile.
        std::thread::Builder::new()
            .name("pa-chez-boot".to_owned())
            .spawn(boot_once)
            .map_err(|e| BootError::Runtime(format!("could not start the boot thread: {e}")))?
            .join()
            .unwrap_or_else(|_| Err(BootError::Runtime("the boot thread panicked".to_owned())))
    })
    .as_ref()
    .map_err(Clone::clone)
}

fn boot_once() -> Result<Runtime, BootError> {
    if PETITE_BOOT.is_empty() || SCHEME_BOOT.is_empty() {
        return Err(BootError::NoBootFiles);
    }
    // SAFETY: runs once per process (under the OnceLock), on the boot thread. Chez reads the
    // 'static boot file bytes. Sbuild_heap activates this thread; it is deactivated before
    // returning and never activated again.
    unsafe {
        ffi::pa_chez_signals_save();
        ffi::Sscheme_init(Some(abnormal_exit));
        ffi::Sregister_boot_file_bytes(
            c"petite".as_ptr(),
            PETITE_BOOT.as_ptr().cast_mut().cast(),
            boot_len(PETITE_BOOT),
        );
        ffi::Sregister_boot_file_bytes(
            c"scheme".as_ptr(),
            SCHEME_BOOT.as_ptr().cast_mut().cast(),
            boot_len(SCHEME_BOOT),
        );
        ffi::Sbuild_heap(std::ptr::null(), None);
        ffi::pa_chez_signals_restore();

        for (name, address) in [
            (
                c"pa_chez_cancel_requested",
                cancel::cancel_requested as extern "C" fn() -> c_int as *mut c_void,
            ),
            (
                c"pa_chez_generation_bytes",
                collection::generation_bytes as extern "C" fn(usize) -> usize as *mut c_void,
            ),
            (
                c"pa_chez_collect_young",
                collection::young as extern "C" fn(usize) -> isize as *mut c_void,
            ),
            (
                c"pa_chez_collect_old",
                collection::old as extern "C" fn(usize, usize) -> c_int as *mut c_void,
            ),
            (
                c"pa_chez_collect_full_done",
                collection::full_done as extern "C" fn(usize) as *mut c_void,
            ),
            (
                c"pa_chez_collect_trip_bytes",
                collection::trip_bytes as extern "C" fn() -> usize as *mut c_void,
            ),
            (
                c"pa_chez_collect_max_generation",
                collection::max_generation as extern "C" fn() -> usize as *mut c_void,
            ),
            (
                c"pa_chez_heap_cap",
                heap::cap_bytes as extern "C" fn() -> usize as *mut c_void,
            ),
            (
                c"pa_chez_step_slice",
                steps::step_slice as extern "C" fn(usize) -> c_int as *mut c_void,
            ),
            (
                c"pa_chez_host_call",
                host::call as extern "C" fn(usize, *const u8, usize) -> isize as *mut c_void,
            ),
            (
                c"pa_chez_host_reply_take",
                host::reply_take as extern "C" fn(*mut u8) as *mut c_void,
            ),
        ] {
            ffi::Sforeign_symbol(name.as_ptr(), address);
        }
        let loaded = load_runtime();
        ffi::Sdeactivate_thread();
        loaded
    }
}

fn boot_len(bytes: &[u8]) -> isize {
    isize::try_from(bytes.len()).expect("a boot file is smaller than isize::MAX")
}

/// Evaluates the runtime source and locks the procedures it returns.
///
/// # Safety
/// The calling thread is active.
unsafe fn load_runtime() -> Result<Runtime, BootError> {
    // SAFETY: the thread is active (caller); each fresh object is locked across the calls that
    // follow its creation, and the vector's elements are read before anything allocates.
    unsafe {
        let source = ffi::Sstring_utf8(
            RUNTIME_SOURCE.as_ptr().cast::<c_char>(),
            isize::try_from(RUNTIME_SOURCE.len()).expect("the runtime source is small"),
        );
        ffi::Slock_object(source);
        let port = ffi::Scall1(top_level(c"open-input-string"), source);
        ffi::Sunlock_object(source);
        let form = ffi::Scall1(top_level(c"read"), port);
        let procedures = ffi::Scall1(top_level(c"eval"), form);
        let [make_sandbox, run_cell, clear_sandbox] = [0, 1, 2].map(|i| {
            ffi::vector_element(procedures, i).inspect(|procedure| ffi::Slock_object(*procedure))
        });
        match (make_sandbox, run_cell, clear_sandbox) {
            (Some(make_sandbox), Some(run_cell), Some(clear_sandbox)) => Ok(Runtime {
                make_sandbox,
                run_cell,
                clear_sandbox,
            }),
            _ => Err(BootError::Runtime(
                "runtime.ss did not return three procedures".to_owned(),
            )),
        }
    }
}

/// The value of a top-level name in Chez's own interaction environment.
///
/// # Safety
/// The calling thread is active.
unsafe fn top_level(name: &CStr) -> Ptr {
    // SAFETY: the caller is active; the names looked up are Chez's own procedures.
    unsafe { ffi::Stop_level_value(ffi::Sstring_to_symbol(name.as_ptr())) }
}
