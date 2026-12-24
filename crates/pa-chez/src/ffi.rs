//! The raw C interface: Chez's exported entry points (`scheme.h`) and the shim's wrappers for
//! its macros (`src/shim.c`). Nothing outside this crate sees these; the safe types in the
//! sibling modules are the only callers.
//!
//! Rules every caller keeps:
//! - Scheme is entered only from a thread that is active (`thread::Activation`).
//! - A `Ptr` held across a call that can allocate (`Scall*`, `Sstring_utf8`) is locked
//!   (`Slock_object`), or the collector may move it; results are copied out with the shim's
//!   readers before the next such call.

use std::ffi::{c_char, c_int, c_void};

/// A Scheme object reference (`ptr` in `scheme.h`).
pub(crate) type Ptr = *mut c_void;

unsafe extern "C" {
    pub(crate) fn Sscheme_init(abnormal_exit: Option<unsafe extern "C" fn()>);
    pub(crate) fn Sregister_boot_file_bytes(name: *const c_char, data: *mut c_void, len: isize);
    pub(crate) fn Sbuild_heap(exec: *const c_char, custom_init: Option<unsafe extern "C" fn()>);
    pub(crate) fn Sforeign_symbol(name: *const c_char, address: *mut c_void);

    pub(crate) fn Sactivate_thread() -> c_int;
    pub(crate) fn Sdeactivate_thread();
    pub(crate) fn Sdestroy_thread() -> c_int;

    pub(crate) fn Sstring_utf8(text: *const c_char, len: isize) -> Ptr;
    pub(crate) fn Sstring_to_symbol(name: *const c_char) -> Ptr;
    pub(crate) fn Stop_level_value(symbol: Ptr) -> Ptr;
    pub(crate) fn Slock_object(object: Ptr);
    pub(crate) fn Sunlock_object(object: Ptr);
    pub(crate) fn Scall1(procedure: Ptr, arg: Ptr) -> Ptr;
    pub(crate) fn Scall2(procedure: Ptr, arg1: Ptr, arg2: Ptr) -> Ptr;

    // src/shim.c
    pub(crate) fn pa_chez_fixnum_value(object: Ptr) -> isize;
    pub(crate) fn pa_chez_is_fixnum(object: Ptr) -> c_int;
    pub(crate) fn pa_chez_is_vector(object: Ptr) -> c_int;
    pub(crate) fn pa_chez_vector_length(object: Ptr) -> isize;
    pub(crate) fn pa_chez_vector_ref(object: Ptr, index: isize) -> Ptr;
    pub(crate) fn pa_chez_is_bytevector(object: Ptr) -> c_int;
    pub(crate) fn pa_chez_bytevector_length(object: Ptr) -> isize;
    pub(crate) fn pa_chez_bytevector_data(object: Ptr) -> *const u8;
    pub(crate) fn pa_chez_signals_save();
    pub(crate) fn pa_chez_signals_restore();
}

/// The UTF-8 text of a Scheme bytevector, copied out. `None` when `object` is not a
/// bytevector or not UTF-8 (the runtime only hands back `string->utf8` results).
///
/// # Safety
/// The calling thread is active and nothing has allocated since `object` was returned.
pub(crate) unsafe fn bytevector_text(object: Ptr) -> Option<String> {
    // SAFETY: the caller keeps `object` live and unmoved; the shim reads its header and data.
    unsafe {
        if pa_chez_is_bytevector(object) == 0 {
            return None;
        }
        let len = usize::try_from(pa_chez_bytevector_length(object)).ok()?;
        let data = pa_chez_bytevector_data(object);
        let bytes = if len == 0 {
            &[][..]
        } else {
            std::slice::from_raw_parts(data, len)
        };
        String::from_utf8(bytes.to_vec()).ok()
    }
}

/// Element `index` of a Scheme vector, `None` when `object` is not a vector that long.
///
/// # Safety
/// The calling thread is active and nothing has allocated since `object` was returned.
pub(crate) unsafe fn vector_element(object: Ptr, index: isize) -> Option<Ptr> {
    // SAFETY: as above; the index is checked against the vector's length first.
    unsafe {
        (pa_chez_is_vector(object) != 0 && index < pa_chez_vector_length(object))
            .then(|| pa_chez_vector_ref(object, index))
    }
}

/// The value of a fixnum, `None` for any other object.
///
/// # Safety
/// The calling thread is active.
pub(crate) unsafe fn fixnum(object: Ptr) -> Option<isize> {
    // SAFETY: the shim only inspects the tag bits and, for a fixnum, the value bits.
    unsafe { (pa_chez_is_fixnum(object) != 0).then(|| pa_chez_fixnum_value(object)) }
}
