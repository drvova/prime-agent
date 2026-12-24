//! A fault Chez cannot recover from (here, out of memory) runs the embedder's fatal-exit hook
//! on the faulting thread and then aborts the process. Run in a child process: the fault ends
//! whatever process it happens in.

mod support;

use std::process::Command;

use pa_chez::{Activation, Sandbox};
use support::run;

/// Set in the child process's environment; the child test does nothing without it.
const CHILD_ENV: &str = "PA_CHEZ_FATAL_CHILD";

/// What the child's hook prints, naming the thread it ran on.
const HOOK_LINE: &str = "fatal hook ran on thread doomed-session";

fn report_fatal_exit() {
    eprintln!(
        "fatal hook ran on thread {}",
        std::thread::current().name().unwrap_or("?")
    );
}

#[test]
fn fatal_exit_child() {
    if std::env::var_os(CHILD_ENV).is_none() {
        return;
    }
    pa_chez::set_fatal_exit_hook(report_fatal_exit).expect("the only hook");
    let doomed = std::thread::Builder::new()
        .name("doomed-session".to_owned())
        .spawn(|| {
            let activation = Activation::enter().expect("boot Chez");
            let mut sandbox = Sandbox::new(&activation, &["make-bytevector", "expt"], &[])
                .expect("build the sandbox");
            // 64 PiB: past every platform's address space (x86_64 and arm64 user space
            // is 128 or 256 TiB), so no allocator grants it and Chez's allocator gives
            // up. 64 TiB was not enough: macOS reserved it and the child was killed while
            // Chez went on with it.
            run(&mut sandbox, &activation, "(make-bytevector (expt 2 56))");
        })
        .expect("spawn the doomed thread");
    doomed.join().expect("the process ends before this returns");
    eprintln!("the fatal error did not end the process");
}

#[test]
fn a_fatal_error_runs_the_hook_then_aborts() {
    let output = Command::new(std::env::current_exe().expect("the test binary"))
        .args([
            "--exact",
            "fatal_exit_child",
            "--nocapture",
            "--test-threads=1",
        ])
        .env(CHILD_ENV, "1")
        .output()
        .expect("run the child process");
    let stderr = String::from_utf8_lossy(&output.stderr);

    assert!(
        !output.status.success(),
        "the child exited normally: {stderr}"
    );
    assert!(stderr.contains(HOOK_LINE), "the hook did not run: {stderr}");
}
