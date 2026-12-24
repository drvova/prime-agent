//! The `prime-agent update` body: the TS->Rust migration path. One step —
//! the update fetches the release installer (the official domain's
//! `https://app.primeintellect.ai/prime-agent/install.sh`, or a
//! distribution build's own; never a GitHub raw or workflow URL) and runs
//! it; the script uninstalls the TypeScript version, installs the latest
//! Rust release, and never touches `~/.prime/agent` (the sessions and
//! configuration). The TUI's `/update` runs the same core out-of-band
//! (`client_update.rs`); both consult pa-core's Homebrew detector before
//! entering the installer funnel.

use crate::config::COMMAND_NAME;
use pa_core::update::homebrew;
use pa_core::update::install::current_platform_alias;
use pa_core::update::installer::{self, InstallerOutput};
use pa_core::update::release::{artifact_for_platform, LatestRelease};

/// TS self-update's no-install exit code: the package manager owns this update.
const SELF_UPDATE_NOT_ATTEMPTED_EXIT_CODE: i32 = 75;

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct UpdateOptions {
    /// `--check`: print the latest release vs the running binary's version,
    /// without installing.
    pub check: bool,
}

/// Run the update command: the funnel (the installer script owns the
/// whole move) or the `--check` report. Returns the process exit code.
pub fn run(options: &UpdateOptions) -> i32 {
    // `--check` is read-only and remains available to Homebrew installs.
    let homebrew_kind = if options.check {
        None
    } else {
        std::env::current_exe()
            .ok()
            .as_deref()
            .and_then(homebrew::managed_kind)
    };
    if let Some(kind) = homebrew_kind {
        println!("{}", homebrew::upgrade_instruction(kind));
        // The refusal must not depend on telemetry. A one-shot runtime is
        // only needed when recording is enabled; failure to record never
        // changes the instruction or the no-install exit code.
        if let Ok(cwd) = std::env::current_dir() {
            let agent_dir = crate::config::get_agent_dir();
            let settings = pa_core::settings::SettingsManager::create(&cwd, &agent_dir);
            let telemetry_runtime = (!crate::mode::telemetry_disabled(&settings))
                .then(|| {
                    tokio::runtime::Builder::new_current_thread()
                        .enable_all()
                        .build()
                })
                .and_then(Result::ok);
            if let Some(runtime) = telemetry_runtime {
                runtime.block_on(async {
                    let client =
                        pa_core::session_engine::telemetry::build_client(&settings, &agent_dir);
                    pa_telemetry::UpdateHomebrewRefusal {
                        kind: kind.as_str(),
                    }
                    .track(&client);
                    let _ = tokio::time::timeout(
                        std::time::Duration::from_millis(
                            pa_tui::interactive::TELEMETRY_EXIT_TIMEOUT_MS,
                        ),
                        client.shutdown(),
                    )
                    .await;
                });
            }
        }
        return SELF_UPDATE_NOT_ATTEMPTED_EXIT_CODE;
    }
    let Ok(runtime) = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    else {
        eprintln!("Error: could not start the update runtime.");
        return 1;
    };
    if options.check {
        return runtime.block_on(run_check());
    }
    // The RESOLVED URL, not the const: a PRIME_AGENT_RUST_INSTALLER_URL
    // pin (a test or a pinned install) changes where the funnel actually
    // fetches from, and the banner must not claim a source the run will
    // not use.
    print_distribution_build();
    println!(
        "Updating to the latest version — fetching the installer from {}:",
        installer::installer_script_url()
    );
    match runtime.block_on(installer::run_installer(InstallerOutput::Inherit)) {
        Ok(installed) => {
            match installed.version {
                Some(version) => {
                    println!("updated to {version} — restart {COMMAND_NAME} to run the new build");
                }
                None => {
                    println!(
                        "updated to the latest build — restart {COMMAND_NAME} to run the new build"
                    );
                }
            }
            0
        }
        Err(failure) => {
            eprintln!("Error: {}", failure.message);
            1
        }
    }
}

/// The local operation on an installer install: `--rollback` restores the
/// previous version the last install kept, `--archive` installs a local
/// release archive. Both run the installer script bundled into this build
/// against the prefix the running binary was installed under. Returns the
/// process exit code.
pub fn run_local(prefix: &std::path::Path, archive: Option<&std::path::Path>) -> i32 {
    let archive = match archive.map(std::path::absolute).transpose() {
        Ok(archive) => archive,
        Err(error) => {
            eprintln!("Error: could not resolve the archive path: {error}");
            return 1;
        }
    };
    let args: Vec<&std::ffi::OsStr> = match &archive {
        Some(path) => vec!["--archive".as_ref(), path.as_os_str()],
        None => vec!["--rollback".as_ref()],
    };
    let Ok(runtime) = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    else {
        eprintln!("Error: could not start the update runtime.");
        return 1;
    };
    #[cfg(windows)]
    let handed_off = installer::caller_owns_payload(prefix);
    match runtime.block_on(installer::run_bundled_installer(prefix, &args)) {
        Ok(installed) => {
            #[cfg(windows)]
            if handed_off {
                // The handed-off child prints its own outcome to the
                // inherited terminal after this process exits; this
                // process never saw the landed version, so the "rolled
                // back to" line would lie. The announcement rides here —
                // the child is spawned by now, so a refused pre-flight
                // (which returns Err below) never announced a background
                // run that does not exist.
                println!(
                    "the {} continues in the background after this command exits — Windows only releases the payload once this process does",
                    if archive.is_some() { "archive install" } else { "rollback" }
                );
                return 0;
            }
            let done = if archive.is_some() {
                "installed"
            } else {
                "rolled back to"
            };
            let version = installed.version.as_deref().unwrap_or("the previous build");
            println!("{done} {version} — restart {COMMAND_NAME} to run it");
            0
        }
        Err(failure) => {
            eprintln!("Error: {}", failure.message);
            1
        }
    }
}

/// A distribution build names itself before `update` and `update --check`
/// (they read its own releases, not the official channel); the official
/// build prints nothing extra.
fn print_distribution_build() {
    match installer::BUILD_DISTRIBUTION {
        installer::Distribution::Official => {}
        installer::Distribution::Build(build) => {
            println!(
                "Build:    {} (updates from {})",
                build.name, build.download_base_url
            );
        }
    }
}

/// The `--check` report: the running version vs the published release
/// (`latest.json`). Nothing downloads.
async fn run_check() -> i32 {
    let target = match installer::current_target() {
        Ok(target) => target,
        Err(error) => {
            eprintln!("Error: {error:#}");
            return 1;
        }
    };
    let running = crate::config::version();
    let base = installer::download_base_url();
    print_distribution_build();
    println!("Platform: {target}");
    println!("Running:  {running}");
    let latest = pa_core::update::release::latest_release(
        running,
        &base,
        std::time::Duration::from_secs(10),
    )
    .await;
    let Ok(Some(latest)) = latest else {
        eprintln!("Error: could not read the release manifest at {base}/latest.json");
        return 1;
    };
    println!("Latest:   {} ({base}/latest.json)", latest.version);
    println!("{}", check_verdict(&latest, running));
    0
}

/// The `--check` verdict line: the update policy decides, and an update
/// needs a build for this platform.
fn check_verdict(latest: &LatestRelease, running: &str) -> String {
    if !pa_core::update::version::is_release_update_candidate(&latest.version, running) {
        return "Up to date.".to_string();
    }
    if artifact_for_platform(latest).is_err() {
        return format!(
            "{} is the latest release, but no build of it is published for {}.",
            latest.version,
            current_platform_alias()
        );
    }
    format!("An update is available — run `{COMMAND_NAME} update` to install it.")
}

#[cfg(test)]
mod tests {
    use super::*;

    use pa_core::update::release::ReleaseArtifact;

    /// A release with a build for this platform.
    fn release(version: &str) -> LatestRelease {
        let platform = current_platform_alias();
        LatestRelease {
            version: version.to_string(),
            artifacts: vec![ReleaseArtifact {
                platform: platform.to_string(),
                file: format!("prime-agent-{version}-{platform}.tar.gz"),
                sha256: "0".repeat(64),
            }],
        }
    }

    #[test]
    fn the_check_verdict_follows_the_update_policy() {
        assert_eq!(check_verdict(&release("1.2.3"), "1.2.3"), "Up to date.");
        assert_eq!(
            check_verdict(&release("1.2.4"), "1.2.3"),
            "An update is available — run `prime-agent update` to install it."
        );
    }

    #[test]
    fn the_check_verdict_needs_a_build_for_this_platform() {
        let unbuilt = LatestRelease {
            version: "1.2.4".to_string(),
            artifacts: Vec::new(),
        };
        assert_eq!(
            check_verdict(&unbuilt, "1.2.3"),
            format!(
                "1.2.4 is the latest release, but no build of it is published for {}.",
                current_platform_alias()
            )
        );
    }
}
