//! The external-editor handoff (TS `openExternalEditor`):
//! `app.editor.external` (default ctrl+g) hands the terminal to the
//! `$VISUAL`/`$EDITOR` child on a temp file and takes the saved text back
//! into the editor.

use anyhow::{Context, Result};

/// The editor command (TS `process.env.VISUAL || process.env.EDITOR`):
/// `$VISUAL` falls through to `$EDITOR` when unset or empty; `None` when
/// no non-empty command is configured at all.
pub(crate) fn editor_command() -> Option<String> {
    let configured = |name: &str| {
        std::env::var(name)
            .ok()
            .filter(|command| !command.is_empty())
    };
    configured("VISUAL").or_else(|| configured("EDITOR"))
}

/// The per-process draft number in the temp file's name.
static DRAFTS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Run `command` on a temp file seeded with `text` and return the saved
/// text (TS: the editor writes the file, the parent re-reads it).
/// `Ok(None)` is a non-zero editor exit — TS keeps the editor text and
/// stays silent; the IO/spawn failure TS swallows is surfaced instead.
/// The temp file is removed on every path past a successful create: we
/// created it, we remove it.
pub(crate) async fn edit(command: &str, text: &str) -> Result<Option<String>> {
    // The name shows in the user's editor buffer; the TS `pi-editor-*`
    // form is scrubbed per the branding rule (a deliberate deviation). The
    // pid and the per-process draft number make the name the draft's own: a
    // millisecond stamp alone collided with another instance's draft opened
    // in the same millisecond, and the exclusive create below then failed.
    let draft = DRAFTS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let path = std::env::temp_dir().join(format!(
        "prime-agent-editor-{}-{draft}.md",
        std::process::id()
    ));
    // O_EXCL (`create_new`): the draft never follows or truncates a
    // pre-planted path or symlink, and 0600 keeps the prompt draft
    // owner-only in the shared temp dir. A pre-existing path fails the create
    // and this ctrl+g surfaces the error row — the path is not ours to
    // overwrite or remove.
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    // A path we did not create is not ours to delete: a failed create returns
    // here, and the cleanup below runs only past a successful one.
    let mut file = options
        .open(&path)
        .with_context(|| format!("write the editor draft to {}", path.display()))?;
    // The write handle is scoped to the write: it drops before the editor
    // child runs (a held-open handle is a Windows sharing violation — the
    // child could not rewrite the path).
    let written = std::io::Write::write_all(&mut file, text.as_bytes());
    drop(file);
    let outcome = if let Err(error) = written {
        Err(error).with_context(|| format!("write the editor draft to {}", path.display()))
    } else {
        // TS splits the command on spaces (`editorCmd.split(" ")`): the
        // first token is the program, the rest its arguments, and the
        // temp path rides last; win32 shells out instead (`shell:
        // process.platform === "win32"`).
        #[cfg(not(windows))]
        let mut editor = {
            let mut tokens = command.split(' ');
            let mut editor = tokio::process::Command::new(tokens.next().unwrap_or_default());
            editor.args(tokens);
            editor
        };
        #[cfg(windows)]
        let mut editor = {
            let mut editor = tokio::process::Command::new("cmd");
            editor.arg("/C").arg(command);
            editor
        };
        editor.arg(&path);
        match editor.status().await {
            Err(error) => {
                Err(error).with_context(|| format!("run the external editor `{command}`"))
            }
            Ok(status) if !status.success() => Ok(None),
            Ok(_) => match std::fs::read_to_string(&path) {
                Err(error) => Err(error)
                    .with_context(|| format!("read the edited draft back from {}", path.display())),
                // TS strips exactly one trailing newline
                // (`readFileSync(tmp).replace(/\n$/, "")`).
                Ok(saved) => Ok(Some(saved.strip_suffix('\n').unwrap_or(&saved).to_string())),
            },
        }
    };
    let _ = std::fs::remove_file(&path);
    outcome
}

#[cfg(all(test, unix))]
mod tests {
    use std::os::unix::fs::PermissionsExt;

    /// The tests that open drafts take turns: the planted-path test names the next draft.
    static TURNS: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

    /// Drafts opened at once each get their own temp file: a millisecond stamp gave drafts
    /// started in the same millisecond one name, and every one after the first failed its
    /// exclusive create with `File exists`.
    #[tokio::test]
    async fn drafts_opened_at_once_each_get_their_own_file() {
        const DRAFTS: usize = 16;
        let _turn = TURNS.lock().await;
        let dir = tempfile::TempDir::new().expect("temp dir");
        let editor = dir.path().join("editor.sh");
        std::fs::write(&editor, "#!/bin/sh\nprintf 'saved\\n' > \"$1\"\n").expect("editor script");
        std::fs::set_permissions(&editor, std::fs::Permissions::from_mode(0o755))
            .expect("chmod editor script");
        let command = editor.to_str().expect("utf-8 editor path").to_string();
        let mut drafts = tokio::task::JoinSet::new();
        for draft in 0..DRAFTS {
            let command = command.clone();
            drafts.spawn(async move { super::edit(&command, &format!("draft {draft}")).await });
        }
        let mut saved = Vec::new();
        while let Some(outcome) = drafts.join_next().await {
            saved.push(
                outcome
                    .expect("the draft task")
                    .map_err(|error| format!("{error:#}")),
            );
        }
        assert_eq!(saved, vec![Ok(Some("saved".to_string())); DRAFTS]);
    }

    /// A path already at the draft's name is not this call's: the create fails, the error is
    /// reported, and the file is left as it was (the cleanup used to delete it).
    #[tokio::test]
    async fn a_planted_draft_path_fails_and_is_left_alone() {
        let _turn = TURNS.lock().await;
        let planted = std::env::temp_dir().join(format!(
            "prime-agent-editor-{}-{}.md",
            std::process::id(),
            super::DRAFTS.load(std::sync::atomic::Ordering::Relaxed)
        ));
        std::fs::write(&planted, "not this draft's").expect("plant the path");
        let outcome = super::edit("true", "draft")
            .await
            .map_err(|error| format!("{error:#}"));
        let left = std::fs::read_to_string(&planted).ok();
        let _ = std::fs::remove_file(&planted);
        assert_eq!(
            (outcome, left),
            (
                Err(format!(
                    "write the editor draft to {}: File exists (os error 17)",
                    planted.display()
                )),
                Some("not this draft's".to_string())
            )
        );
    }
}
