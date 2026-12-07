//! Process identity, shared by pa-core and pa-daemon (session leases, wire auth).
//!
//! `process_start_id` is the pid-reuse identity: a match proves the pid still names the same
//! process; `None` means owners trust liveness checks alone.

/// The pid-reuse identity: `/proc/<pid>/stat` field 22 (starttime) as
/// `proc:<starttime>`, else the portable `ps:<lstart>` identity (TS
/// `getPsProcessStartId`) - by running `ps -o lstart=` when the pid still
/// exists. A recycled pid has a different start time, so a
/// recorded identity that still matches proves the pid still names the
/// same process. `None` only when the platform exposes neither - owners
/// then trust liveness checks alone, exactly like TS records with
/// `processStartId: undefined`.
#[cfg(unix)]
#[must_use]
pub fn process_start_id(pid: u32) -> Option<String> {
    if pid == 0 {
        return None;
    }
    if let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) {
        let command_end = stat.rfind(')')?;
        let start_time = stat[command_end + 2..].split(' ').nth(19)?;
        if !start_time.is_empty() {
            return Some(format!("proc:{start_time}"));
        }
    }
    ps_process_start_id(pid)
}

/// The `ps -p <pid> -o lstart=` fallback (TS `getPsProcessStartId`): `lstart`
/// renders in the subprocess timezone and locale, so both are pinned for a
/// durable identity. Formatted `ps:<lstart>` - the exact value the TS
/// product records on BSD. A pid that `kill(0)` reports gone
/// answers `None` without spawning `ps`.
#[cfg(unix)]
fn ps_process_start_id(pid: u32) -> Option<String> {
    if matches!(pid_exists(pid), Ok(false)) {
        return None;
    }
    let output = crate::session_scope::std_command("ps")
        .args(["-p", &pid.to_string(), "-o", "lstart="])
        .env("LC_ALL", "C")
        .env("LC_TIME", "C")
        .env("LANG", "C")
        .env("TZ", "UTC")
        .output()
        .ok()?;
    let start_time = String::from_utf8_lossy(&output.stdout).trim().to_string();
    (!start_time.is_empty()).then(|| format!("ps:{start_time}"))
}

/// Windows: the process creation time in 100ns ticks since 1601-01-01 UTC
/// (`GetProcessTimes`), formatted `win:<ticks>` - the same value the TS
/// product records via PowerShell `StartTime.ToUniversalTime().Ticks`
/// (TS `getWindowsProcessStartId`); a recycled pid has a different
/// creation time, so the identity check is exact.
#[cfg(windows)]
#[must_use]
pub fn process_start_id(pid: u32) -> Option<String> {
    if pid == 0 {
        return None;
    }
    let handle = winapi::open_process(winapi::PROCESS_QUERY_LIMITED_INFORMATION, pid)?;
    let ticks = winapi::process_creation_ticks(handle);
    winapi::close_handle(handle);
    ticks.map(|ticks| format!("win:{ticks}"))
}

#[cfg(not(any(unix, windows)))]
pub fn process_start_id(_pid: u32) -> Option<String> {
    None
}

/// The executable a live pid runs, best-effort (`None` when the platform cannot answer). Names the
/// lease holder in the session-hold refusal; an unresolvable holder stays anonymous, never a guess.
#[cfg(target_os = "linux")]
#[must_use]
pub fn process_executable_path(pid: u32) -> Option<std::path::PathBuf> {
    if pid == 0 {
        return None;
    }
    std::fs::read_link(format!("/proc/{pid}/exe")).ok()
}

/// Other unixes do not expose `/proc/<pid>/exe`.
#[cfg(all(unix, not(target_os = "linux")))]
pub fn process_executable_path(_pid: u32) -> Option<std::path::PathBuf> {
    None
}

/// Windows: `QueryFullProcessImageNameW` under the identity ladder's query access.
#[cfg(windows)]
#[must_use]
pub fn process_executable_path(pid: u32) -> Option<std::path::PathBuf> {
    if pid == 0 {
        return None;
    }
    let handle = winapi::open_process(winapi::PROCESS_QUERY_LIMITED_INFORMATION, pid)?;
    let mut buffer = [0u16; 1024];
    #[expect(
        clippy::cast_possible_truncation,
        reason = "the buffer is a fixed [u16; 1024]: the length never exceeds u32"
    )]
    let mut size = buffer.len() as u32;
    // Writes the process image path into `buffer` (at most `size` wide
    // chars, NUL-terminated); a 0 return means the query failed. The
    // hand-declared `winapi` wrappers are safe fns, so no `unsafe` here.
    let written = winapi::query_full_process_image_name(
        handle,
        buffer.as_mut_ptr(),
        std::ptr::from_mut(&mut size),
    );
    winapi::close_handle(handle);
    if written == 0 {
        return None;
    }
    let end = buffer[..(size as usize).min(buffer.len())]
        .iter()
        .position(|wide| *wide == 0)
        .unwrap_or((size as usize).min(buffer.len()));
    Some(std::path::PathBuf::from(String::from_utf16_lossy(
        &buffer[..end],
    )))
}

#[cfg(not(any(unix, windows)))]
pub fn process_executable_path(_pid: u32) -> Option<std::path::PathBuf> {
    None
}

// Suspend-to-background signal control. Lives here because pa-tui depends on pa-types alone.

/// Stop the caller's whole process group with SIGTSTP; execution continues after SIGCONT.
///
/// # Errors
///
/// Returns an error when delivering `SIGTSTP` to the process group fails.
#[cfg(unix)]
pub fn stop_own_process_group() -> anyhow::Result<()> {
    // SAFETY: delivers SIGTSTP to the caller's own process group; the
    // default disposition stops it, exactly like the terminal's own
    // Ctrl+Z (ISIG) would.
    if unsafe { libc::kill(0, libc::SIGTSTP) } != 0 {
        anyhow::bail!(
            "stopping the process group failed: {}",
            std::io::Error::last_os_error()
        );
    }
    Ok(())
}

/// No-op SIGINT handler for the suspended window: a real handler, not `SIG_IGN`, because the kernel
/// evaluates the disposition at delivery, so an ignored signal still pends and would kill the
/// process after the default is restored.
#[cfg(unix)]
extern "C" fn swallow_sigint(_signal: libc::c_int) {}

/// Ignore SIGINT for the suspended window: Ctrl+C at the shell must not kill the backgrounded
/// process.
///
/// # Errors
///
/// Returns an error when setting the no-op `SIGINT` handler fails.
#[cfg(unix)]
pub fn ignore_sigint_for_suspend() -> anyhow::Result<()> {
    // SAFETY: swaps only the SIGINT disposition to the no-op handler.
    // The fn-item cast goes through the fn-pointer type so no
    // fn-item-to-integer warning fires under `-D warnings`.
    let handler: extern "C" fn(libc::c_int) = swallow_sigint;
    if unsafe { libc::signal(libc::SIGINT, handler as libc::sighandler_t) } == libc::SIG_ERR {
        anyhow::bail!(
            "ignoring SIGINT for suspend failed: {}",
            std::io::Error::last_os_error()
        );
    }
    Ok(())
}

/// Restore SIGINT's default disposition on the SIGCONT resume.
///
/// # Errors
///
/// Returns an error when restoring the default `SIGINT` disposition fails.
#[cfg(unix)]
pub fn restore_default_sigint() -> anyhow::Result<()> {
    // A SIGINT sent inside the shielded window can still be pending: the kernel hands a
    // process-directed signal to one thread, and that thread may not have run yet (a loaded
    // machine, or a process just continued from a stop) while this one already resumes. The
    // disposition is read at delivery, so it would meet the default restored below and kill the
    // process. Setting `SIG_IGN` discards a pending signal (POSIX); it is set only when one is
    // pending, so a child spawned meanwhile inherits an ignored SIGINT only then. `sigpending`
    // reports only the signals the calling thread blocks, so this thread blocks SIGINT for the
    // look and the swaps; another thread that takes the signal meanwhile runs the shield's
    // handler.
    // SAFETY: the sets are zeroed, then filled by `sigemptyset`/`sigaddset`/`sigpending`; the
    // mask change is undone below on this same thread.
    let (pending, previous_mask) = unsafe {
        let mut sigint: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&raw mut sigint);
        libc::sigaddset(&raw mut sigint, libc::SIGINT);
        let mut previous: libc::sigset_t = std::mem::zeroed();
        libc::pthread_sigmask(libc::SIG_BLOCK, &raw const sigint, &raw mut previous);
        let mut pending: libc::sigset_t = std::mem::zeroed();
        let found = libc::sigpending(&raw mut pending) == 0
            && libc::sigismember(&raw const pending, libc::SIGINT) == 1;
        (found, previous)
    };
    // SAFETY: swaps only the SIGINT disposition to SIG_IGN, which discards the pending one.
    let restored =
        if pending && unsafe { libc::signal(libc::SIGINT, libc::SIG_IGN) } == libc::SIG_ERR {
            Err(anyhow::anyhow!(
                "discarding the SIGINT pending after suspend failed: {}",
                std::io::Error::last_os_error()
            ))
        // SAFETY: swaps only the SIGINT disposition back to SIG_DFL.
        } else if unsafe { libc::signal(libc::SIGINT, libc::SIG_DFL) } == libc::SIG_ERR {
            Err(anyhow::anyhow!(
                "restoring the default SIGINT after suspend failed: {}",
                std::io::Error::last_os_error()
            ))
        } else {
            Ok(())
        };
    // SAFETY: puts back the mask this thread had before the block above.
    unsafe {
        libc::pthread_sigmask(
            libc::SIG_SETMASK,
            &raw const previous_mask,
            std::ptr::null_mut(),
        );
    }
    restored
}

/// Suspend-to-background is a POSIX process-group surface.
///
/// # Errors
///
/// Always errors on non-unix platforms: no POSIX process group to stop.
#[cfg(not(unix))]
pub fn stop_own_process_group() -> anyhow::Result<()> {
    anyhow::bail!("suspend to background requires a POSIX process group")
}

/// The suspended-window SIGINT shield is POSIX-only.
///
/// # Errors
///
/// Always errors on non-unix platforms: no SIGINT disposition to set.
#[cfg(not(unix))]
pub fn ignore_sigint_for_suspend() -> anyhow::Result<()> {
    anyhow::bail!("suspend to background requires a POSIX process group")
}

/// The resume-side SIGINT restore is POSIX-only.
///
/// # Errors
///
/// Always errors on non-unix platforms: no SIGINT disposition to restore.
#[cfg(not(unix))]
pub fn restore_default_sigint() -> anyhow::Result<()> {
    anyhow::bail!("suspend to background requires a POSIX process group")
}

/// TS `processIdExists`: `kill(pid, 0)` checks existence only. ESRCH and a
/// pid beyond `pid_t`'s range (which must not wrap into kill's negative
/// "every process" argument) do not exist; EPERM does - the pid is just
/// not ours to signal.
#[cfg(unix)]
fn pid_exists(pid: u32) -> std::io::Result<bool> {
    let Ok(pid) = libc::pid_t::try_from(pid) else {
        return Ok(false);
    };
    // SAFETY: signal 0 delivers nothing; it only checks the pid.
    if unsafe { libc::kill(pid, 0) } == 0 {
        return Ok(true);
    }
    let error = std::io::Error::last_os_error();
    match error.raw_os_error() {
        Some(libc::ESRCH) => Ok(false),
        Some(libc::EPERM) => Ok(true),
        _ => Err(error),
    }
}

/// True only for a process that is actually running: zombies do not count
/// (TS `isProcessAlive`). Errors when the platform cannot answer.
///
/// `/proc` is authoritative where it is mounted (Linux); platforms without
/// it (BSD) previously read every live process as dead here, so lease
/// staleness judged a live owner reclaimable. The fallback restores the TS
/// semantics: the `kill(pid, 0)` existence probe (EPERM counts as alive -
/// the pid exists but is not ours to signal) plus the zombie demotion
/// (`ps`).
///
/// # Errors
///
/// Returns an error when the `kill(pid, 0)` probe fails with an error
/// other than `ESRCH` (dead) or `EPERM` (alive), or when the zombie
/// demotion cannot run.
#[cfg(unix)]
pub fn is_process_alive(pid: u32) -> anyhow::Result<bool> {
    if pid == 0 {
        return Ok(false);
    }
    if std::path::Path::new(&format!("/proc/{pid}")).exists() {
        // A zombie still owns /proc; treat it as dead for lease purposes.
        if let Ok(status) = std::fs::read_to_string(format!("/proc/{pid}/status")) {
            if let Some(state) = status.lines().find_map(|l| l.strip_prefix("State:")) {
                return Ok(!state.trim_start().starts_with('Z'));
            }
        }
        return Ok(true);
    }
    // No /proc entry: either the platform has no /proc or the pid is gone.
    if !pid_exists(pid)
        .map_err(|error| anyhow::anyhow!("kill(0) liveness probe failed: {error}"))?
    {
        return Ok(false);
    }
    // The pid resolves: demote zombies (TS `isZombieProcess`) - there is
    // no /proc state line to read here.
    let zombie = {
        let output = crate::session_scope::std_command("ps")
            .args(["-p", &pid.to_string(), "-o", "stat="])
            .output()?;
        String::from_utf8_lossy(&output.stdout)
            .trim_start()
            .starts_with('Z')
    };
    Ok(!zombie)
}

/// Windows: handle-existence probe with the `STILL_ACTIVE` exit-code check. An access-denied probe
/// reads alive: lease owners must not treat it as a dead owner.
///
/// # Errors
///
/// This arm does not fail: every query outcome maps to alive or dead.
#[cfg(windows)]
pub fn is_process_alive(pid: u32) -> anyhow::Result<bool> {
    if pid == 0 {
        return Ok(false);
    }
    Ok(winapi::is_still_active(pid))
}

#[cfg(not(any(unix, windows)))]
pub fn is_process_alive(_pid: u32) -> anyhow::Result<bool> {
    anyhow::bail!("process liveness is not implemented on this platform")
}

/// The kernel32 surface the Windows identity/liveness queries need, as a
/// hand-declared extern wall (repo policy: pinned constants and externs,
/// no windows-sys dependency - same policy as the named-pipe transport).
#[cfg(windows)]
mod winapi {
    #![expect(
        non_snake_case,
        reason = "the hand-declared kernel32 externs keep their Win32 names"
    )]

    use std::ffi::c_void;

    /// `winnt.h`: query the process without operating on it.
    pub(crate) const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
    /// `winerror.h` `STILL_ACTIVE`: the exit code a running process reports.
    pub(crate) const STILL_ACTIVE: u32 = 259;
    /// `winerror.h` `ERROR_ACCESS_DENIED`: the pid exists but is not ours to query.
    const ERROR_ACCESS_DENIED: u32 = 5;

    /// A Win32 `FILETIME`: 100ns ticks since 1601-01-01 UTC, split 32/32.
    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct FileTime {
        dwLowDateTime: u32,
        dwHighDateTime: u32,
    }

    impl FileTime {
        fn ticks(self) -> u64 {
            (u64::from(self.dwHighDateTime)) << 32 | u64::from(self.dwLowDateTime)
        }
    }

    type Handle = *mut c_void;

    extern "system" {
        fn OpenProcess(access: u32, inherit_handle: i32, process_id: usize) -> Handle;
        fn CloseHandle(handle: Handle) -> i32;
        fn QueryFullProcessImageNameW(
            handle: Handle,
            flags: u32,
            exe_name: *mut u16,
            size: *mut u32,
        ) -> i32;
        fn GetExitCodeProcess(handle: Handle, exit_code: *mut u32) -> i32;
        fn GetProcessTimes(
            handle: Handle,
            creation_time: *mut FileTime,
            exit_time: *mut FileTime,
            kernel_time: *mut FileTime,
            user_time: *mut FileTime,
        ) -> i32;
        fn GetLastError() -> u32;
    }

    /// Open a query handle, `None` when the pid does not resolve.
    pub(crate) fn open_process(access: u32, pid: u32) -> Option<Handle> {
        let handle = unsafe { OpenProcess(access, 0, pid as usize) };
        (!handle.is_null()).then_some(handle)
    }

    pub(crate) fn close_handle(handle: Handle) {
        unsafe { CloseHandle(handle) };
    }

    /// The full process image path (`QueryFullProcessImageNameW`), `0` on failure.
    pub(crate) fn query_full_process_image_name(
        handle: Handle,
        buffer: *mut u16,
        size: *mut u32,
    ) -> i32 {
        // SAFETY: the caller owns `buffer`/`size` for the call's duration.
        unsafe { QueryFullProcessImageNameW(handle, 0, buffer, size) }
    }

    /// The creation-time ticks of the process, `None` when the query fails.
    pub(crate) fn process_creation_ticks(handle: Handle) -> Option<u64> {
        let mut creation = FileTime::default();
        let mut exit = FileTime::default();
        let mut kernel = FileTime::default();
        let mut user = FileTime::default();
        let ok = unsafe {
            GetProcessTimes(
                handle,
                std::ptr::from_mut(&mut creation),
                std::ptr::from_mut(&mut exit),
                std::ptr::from_mut(&mut kernel),
                std::ptr::from_mut(&mut user),
            )
        };
        (ok != 0).then(|| creation.ticks())
    }

    /// True when the pid names a running process; an access-denied probe reads alive: a lease owner
    /// must never look dead because the probe was denied.
    pub(crate) fn is_still_active(pid: u32) -> bool {
        let Some(handle) = open_process(PROCESS_QUERY_LIMITED_INFORMATION, pid) else {
            return unsafe { GetLastError() } == ERROR_ACCESS_DENIED;
        };
        let mut exit_code = 0;
        let ok = unsafe { GetExitCodeProcess(handle, std::ptr::from_mut(&mut exit_code)) };
        close_handle(handle);
        ok != 0 && exit_code == STILL_ACTIVE
    }
}

#[cfg(all(test, windows))]
mod windows_tests {
    use super::*;

    #[test]
    fn self_process_identity_and_liveness() {
        let id = process_start_id(std::process::id());
        let Some(id) = id else {
            panic!("a live process must expose its creation-time identity");
        };
        assert!(id.starts_with("win:") && id[4..].chars().all(|c| c.is_ascii_digit()));
        assert_eq!(process_start_id(std::process::id()), Some(id));
        assert!(is_process_alive(std::process::id()).unwrap_or(false));
    }

    #[test]
    fn invalid_pid_is_dead() {
        assert_eq!(process_start_id(0), None);
        assert_eq!(process_start_id(u32::MAX), None);
        assert!(!is_process_alive(0).unwrap_or(true));
        assert!(!is_process_alive(u32::MAX).unwrap_or(true));
    }
}

/// Both probe families are reachable on Linux: a pid without a /proc entry
/// takes the kill(0) fallback.
#[cfg(all(test, unix))]
mod liveness_tests {
    use super::*;

    /// This very process reads alive wherever the probe lands: /proc's
    /// state line on Linux, kill(0) + the process record where /proc is
    /// not mounted.
    #[test]
    fn a_live_process_reads_alive() {
        assert!(is_process_alive(std::process::id()).expect("liveness probe"));
    }

    /// Must not wrap into kill's negative "every process" argument.
    #[test]
    fn a_pid_beyond_the_pidt_range_is_dead() {
        assert!(!is_process_alive(u32::MAX).expect("liveness probe"));
    }

    #[test]
    fn a_nonexistent_pid_reads_dead_through_the_fallback() {
        assert!(!is_process_alive(100_000_000).expect("liveness probe"));
    }

    /// A dead pid answers `None` without spawning `ps`: the parent re-runs
    /// this test with a `PATH` whose only `ps` is a fake that would turn
    /// any spawn into `Some("ps:...")`.
    #[test]
    fn a_dead_pid_has_no_identity_and_spawns_no_ps() {
        use std::os::unix::fs::PermissionsExt;
        const CHILD: &str = "PA_TYPES_DEAD_PID_PS_CHILD";
        if crate::session_scope::var_os(CHILD).is_none() {
            let dir = tempfile::tempdir().expect("temp dir");
            let fake_ps = dir.path().join("ps");
            std::fs::write(&fake_ps, "#!/bin/sh\necho 'Thu Jan  1 00:00:00 1970'\n")
                .expect("write the fake ps");
            std::fs::set_permissions(&fake_ps, std::fs::Permissions::from_mode(0o755))
                .expect("make the fake ps executable");
            let output = crate::session_scope::std_command(
                std::env::current_exe().expect("test binary"),
            )
            .args([
                "--exact",
                "platform::process::liveness_tests::a_dead_pid_has_no_identity_and_spawns_no_ps",
            ])
            .env(CHILD, "1")
            .env("PATH", dir.path())
            .output()
            .expect("re-run with only the fake ps on PATH");
            assert!(
                output.status.success(),
                "{}{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
            return;
        }
        // A spawned `ps` resolves to the fake and would answer `Some("ps:...")`.
        assert!(!crate::session_scope::std_command("ps")
            .output()
            .unwrap()
            .stdout
            .is_empty());
        assert_eq!(process_start_id(100_000_000), None);
        assert!(process_start_id(std::process::id()).is_some());
    }
}

/// The suspended window's SIGINT shield: the dispositions are really
/// installed (a caught handler while suspended — the kernel evaluates
/// the disposition at delivery, so a shield must be a handler, not
/// `SIG_IGN` — and the default restored on resume).
#[cfg(all(test, unix))]
mod suspend_shield_tests {
    use super::*;

    /// SIGINT's current disposition: default, ignored, or caught (queried
    /// through `sigaction`; /proc's signal-mask lines are not surfaced).
    fn sigint_disposition() -> &'static str {
        let mut action: libc::sigaction = unsafe { std::mem::zeroed() };
        // SAFETY: queries SIGINT's disposition into `action`.
        unsafe { libc::sigaction(libc::SIGINT, std::ptr::null(), &raw mut action) };
        let handler = action.sa_sigaction;
        if handler == libc::SIG_DFL {
            "default"
        } else if handler == libc::SIG_IGN {
            "ignored"
        } else {
            "caught"
        }
    }

    /// SIGINT's disposition is process-wide: the tests that change it take turns.
    static DISPOSITION_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

    fn disposition_lock() -> std::sync::MutexGuard<'static, ()> {
        DISPOSITION_LOCK
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    #[test]
    fn shield_installs_a_handler_and_restore_returns_the_default() {
        let _turn = disposition_lock();
        // Some other lib test leaves SIGINT ignored; record and restore the starting disposition.
        let before = sigint_disposition();
        ignore_sigint_for_suspend().expect("shield");
        assert_eq!(
            sigint_disposition(),
            "caught",
            "the shield is a caught handler (a queued signal delivered to a stopped process is evaluated at delivery — SIG_IGN would let a pending SIGINT kill the process after the resume restored the default)"
        );
        restore_default_sigint().expect("restore");
        assert_eq!(
            sigint_disposition(),
            "default",
            "the resume restored the default disposition"
        );
        // SAFETY: restores the disposition this test started with.
        unsafe {
            libc::signal(
                libc::SIGINT,
                if before == "ignored" {
                    libc::SIG_IGN
                } else {
                    libc::SIG_DFL
                },
            );
        }
    }

    /// A SIGINT the shield took but no thread has handled yet (it pends here on a thread that
    /// blocks it, as it does on one the scheduler has not run) is discarded by the restore: left
    /// pending, it meets the default at delivery and kills the process (the external editor's
    /// own `kill -INT 0` did that to the TUI under load).
    #[test]
    fn restore_discards_a_sigint_the_shield_took_but_had_not_delivered() {
        let _turn = disposition_lock();
        let before = sigint_disposition();
        ignore_sigint_for_suspend().expect("shield");
        // SAFETY: blocks SIGINT on this test thread only and sends it to this thread, where it
        // pends; the mask is put back below only once nothing pends.
        let previous_mask = unsafe {
            let mut sigint: libc::sigset_t = std::mem::zeroed();
            libc::sigemptyset(&raw mut sigint);
            libc::sigaddset(&raw mut sigint, libc::SIGINT);
            let mut previous: libc::sigset_t = std::mem::zeroed();
            libc::pthread_sigmask(libc::SIG_BLOCK, &raw const sigint, &raw mut previous);
            libc::pthread_kill(libc::pthread_self(), libc::SIGINT);
            previous
        };
        restore_default_sigint().expect("restore");
        // SAFETY: reads this thread's pending set into the zeroed set.
        let still_pending = unsafe {
            let mut pending: libc::sigset_t = std::mem::zeroed();
            libc::sigpending(&raw mut pending);
            libc::sigismember(&raw const pending, libc::SIGINT) == 1
        };
        let restored = (sigint_disposition(), still_pending);
        // Unblocking a SIGINT still pending under the default would kill the test binary; a
        // blocked one is dropped with this thread.
        if !still_pending {
            // SAFETY: puts back this thread's mask and the disposition the test started with.
            unsafe {
                libc::pthread_sigmask(
                    libc::SIG_SETMASK,
                    &raw const previous_mask,
                    std::ptr::null_mut(),
                );
                if before == "ignored" {
                    libc::signal(libc::SIGINT, libc::SIG_IGN);
                }
            }
        }
        assert_eq!(
            restored,
            ("default", false),
            "the restore set the default and discarded the SIGINT pending from the shielded window"
        );
    }
}

/// The executable-path probe: the own pid resolves to the running binary, pid 0 never does.
#[cfg(test)]
mod executable_path_tests {
    use super::*;

    #[test]
    fn own_pid_resolves_and_zero_does_not() {
        let resolved = process_executable_path(std::process::id())
            .expect("the own pid's executable must resolve");
        let current = std::env::current_exe().expect("current_exe");
        let resolved_name = resolved
            .file_name()
            .map_or_default(|name| name.to_string_lossy().to_string());
        let current_name = current
            .file_name()
            .map_or_default(|name| name.to_string_lossy().to_string());
        assert_eq!(
            resolved_name, current_name,
            "the own pid must resolve to the running executable ({resolved:?} vs {current:?})"
        );
        assert_eq!(process_executable_path(0), None);
    }
}
