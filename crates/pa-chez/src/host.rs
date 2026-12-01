//! Rust functions a sandbox can call: string in, string out.
//!
//! A host function is bound into a sandbox as a one-argument Scheme procedure. A call converts
//! the string argument to locked UTF-8, calls `pa_chez_host_call` as a collect-safe foreign
//! procedure (the thread is deactivated for the call, so a host function that blocks never
//! stalls another thread's collection), and turns the reply into a string or, for an `Err`,
//! a raised Scheme error condition whose message is the error text.

use std::cell::RefCell;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::{Arc, Mutex, PoisonError, Weak};

/// What a host function returns: the reply text, or an error text raised in the cell.
pub type HostResult = Result<String, String>;

type HostCall = dyn Fn(&str) -> HostResult + Send + Sync;

struct Entry {
    index: usize,
    name: String,
    call: Box<HostCall>,
}

/// A registered host function. Bind it into sandboxes with
/// [`Sandbox::new`](crate::Sandbox::new); a sandbox keeps its host functions alive, and a call
/// from Scheme runs on the cell's thread. Cloning shares the function.
///
/// A host function must not enter Scheme itself (its thread is deactivated during the call)
/// and should observe its own cancellation when it can block for long: a cell's
/// [`CancelToken`](crate::CancelToken) is checked only once the host function returns. A panic
/// in a host function is caught and raised in the cell as an error.
#[derive(Clone)]
pub struct HostFunction(Arc<Entry>);

impl std::fmt::Debug for HostFunction {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_tuple("HostFunction").field(&self.0.name).finish()
    }
}

/// Every host function ever registered, by index. An entry stays only as long as a
/// `HostFunction` (or a sandbox holding one) does; indices are never reused, so a stale
/// procedure can only find its own function gone.
static REGISTRY: Mutex<Vec<Weak<Entry>>> = Mutex::new(Vec::new());

thread_local! {
    /// The reply of this thread's last host call, until `pa_chez_host_reply_take` copies it.
    static REPLY: RefCell<Vec<u8>> = const { RefCell::new(Vec::new()) };
}

impl HostFunction {
    /// Registers `call` under `name`, the Scheme name sandboxes bind it to. The name must be
    /// a plain identifier with no whitespace; [`Sandbox::new`](crate::Sandbox::new) refuses
    /// one that is not.
    pub fn new(
        name: impl Into<String>,
        call: impl Fn(&str) -> HostResult + Send + Sync + 'static,
    ) -> Self {
        let mut registry = REGISTRY.lock().unwrap_or_else(PoisonError::into_inner);
        let entry = Arc::new(Entry {
            index: registry.len(),
            name: name.into(),
            call: Box::new(call),
        });
        registry.push(Arc::downgrade(&entry));
        Self(entry)
    }

    /// The Scheme name the function is bound to.
    #[must_use]
    pub fn name(&self) -> &str {
        &self.0.name
    }

    pub(crate) fn index(&self) -> usize {
        self.0.index
    }
}

/// `pa_chez_host_call`: runs host function `index` on `len` bytes of UTF-8 at `data` (a locked
/// bytevector), leaves the reply in this thread's slot, and returns its length, or `-1 -
/// length` for an error reply.
pub(crate) extern "C" fn call(index: usize, data: *const u8, len: usize) -> isize {
    let input = if len == 0 {
        &[][..]
    } else {
        // SAFETY: Scheme passes a locked bytevector's data and its length; it stays in place
        // for the whole call.
        unsafe { std::slice::from_raw_parts(data, len) }
    };
    let entry = REGISTRY
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .get(index)
        .and_then(Weak::upgrade);
    let reply = match (entry, std::str::from_utf8(input)) {
        (Some(entry), Ok(text)) => match catch_unwind(AssertUnwindSafe(|| (entry.call)(text))) {
            Ok(result) => result,
            Err(_) => Err(format!("host function {} panicked", entry.name)),
        },
        (Some(entry), Err(_)) => Err(format!(
            "host function {} was passed invalid UTF-8",
            entry.name
        )),
        (None, _) => Err("host function is no longer registered".to_owned()),
    };
    let (bytes, error) = match reply {
        Ok(text) => (text.into_bytes(), false),
        Err(text) => (text.into_bytes(), true),
    };
    let len = isize::try_from(bytes.len()).unwrap_or(isize::MAX);
    REPLY.set(bytes);
    if error {
        (-1_isize).saturating_sub(len)
    } else {
        len
    }
}

/// `pa_chez_host_reply_take`: copies this thread's waiting reply to `out` (a bytevector of the
/// reply's length) and clears the slot.
pub(crate) extern "C" fn reply_take(out: *mut u8) {
    let bytes = REPLY.take();
    if !bytes.is_empty() {
        // SAFETY: Scheme allocated `out` with the length `call` returned for these bytes, and
        // the thread is active, so the bytevector does not move during the copy.
        unsafe { std::ptr::copy_nonoverlapping(bytes.as_ptr(), out, bytes.len()) };
    }
}

/// Drops a reply a stopped cell never took.
pub(crate) fn clear_reply() {
    REPLY.take();
}
