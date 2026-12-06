//! The self-update command core: the staged-activation update.
//! `prime-agent update` and `prime-agent package update`'s self target
//! both run this one body, so the two entry points cannot diverge.

/// One parsed self-update invocation: `prime-agent update`'s options or the
/// `package update` self target's.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SelfUpdateOptions {
    pub force: bool,
    pub rollback: bool,
    /// The manual/direct install payload (`prime-agent update --archive`).
    pub archive: Option<std::path::PathBuf>,
    /// The `http(s)://` origin recorded as the release's install source.
    pub source: Option<String>,
}

/// Run the native self-update (the staged-activation flow). Returns the exit
/// code; failures print the `Error: …` line and exit 1 (including the
/// installer-ownership message verbatim).
pub fn run(options: &SelfUpdateOptions) -> i32 {
    let command_options = crate::update_flow::update_command::UpdateCommandOptions {
        force: options.force,
        rollback: options.rollback,
        archive: options.archive.clone(),
        source: options.source.clone(),
    };
    let runtime = match tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    {
        Ok(runtime) => runtime,
        Err(error) => {
            eprintln!("Error: Could not start the update runtime: {error}.");
            return 1;
        }
    };
    match runtime.block_on(crate::update_flow::update_command::run_update_command(
        &command_options,
    )) {
        Ok(code) => code,
        Err(error) => {
            eprintln!("Error: {error:#}");
            1
        }
    }
}
