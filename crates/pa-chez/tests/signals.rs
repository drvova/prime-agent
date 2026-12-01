//! Booting Chez leaves the process's signal handlers as they were: Chez installs its own for
//! SIGSEGV, SIGBUS and others while it boots, which would replace Rust's stack-overflow
//! handler.

#![cfg(unix)]

use std::mem::MaybeUninit;

/// The signals Chez's boot takes over.
const SIGNALS: [libc::c_int; 7] = [
    libc::SIGINT,
    libc::SIGQUIT,
    libc::SIGILL,
    libc::SIGFPE,
    libc::SIGBUS,
    libc::SIGSEGV,
    libc::SIGPIPE,
];

/// The flags that change how a handler runs. glibc adds `SA_RESTORER` to any action it
/// installs, a default one included, so that flag is not compared.
const BEHAVIOR_FLAGS: libc::c_int =
    libc::SA_SIGINFO | libc::SA_ONSTACK | libc::SA_RESTART | libc::SA_NODEFER | libc::SA_RESETHAND;

/// Each signal's installed handler address and behavior flags.
fn handlers() -> Vec<(libc::c_int, libc::sighandler_t, libc::c_int)> {
    SIGNALS
        .iter()
        .map(|&signal| {
            let mut action = MaybeUninit::<libc::sigaction>::zeroed();
            // SAFETY: a null new action only reads the current one into `action`.
            let status = unsafe { libc::sigaction(signal, std::ptr::null(), action.as_mut_ptr()) };
            assert_eq!(status, 0, "sigaction({signal})");
            // SAFETY: sigaction filled it in.
            let action = unsafe { action.assume_init() };
            (
                signal,
                action.sa_sigaction,
                action.sa_flags & BEHAVIOR_FLAGS,
            )
        })
        .collect()
}

#[test]
fn boot_keeps_the_processs_signal_handlers() {
    let before = handlers();
    pa_chez::boot().expect("boot Chez");
    let after = handlers();

    // Rust's runtime installed its SIGSEGV/SIGBUS handler before the test ran; it is still the
    // one in force.
    assert_ne!(before[5].1, libc::SIG_DFL);
    assert_eq!(after, before);
}
