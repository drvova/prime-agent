use super::{condense, Condensed};

/// `lines` as one output, padded with `filler` lines to past the minimum.
fn output(lines: &[&str], filler: &str, padding: usize) -> String {
    let mut all: Vec<String> = lines.iter().map(|line| (*line).to_string()).collect();
    all.extend((0..padding).map(|at| filler.replace("{}", &at.to_string())));
    all.join("\n")
}

fn condensed(kind: &'static str, text: &str) -> Condensed {
    Condensed {
        kind,
        text: text.to_string(),
    }
}

/// Only the forms people read are condensed: a machine-read form, a compound
/// script, another command, or a short output is returned as it is.
#[test]
fn only_a_plain_long_human_form_is_condensed() {
    let progress = output(&[], "   Compiling crate{} v0.1.0", 20);
    for (command, condenses) in [
        ("cargo build", true),
        ("cd crates/x && cargo +nightly clippy --all-targets", true),
        ("cargo test", false),
        ("cargo build | tee log", false),
        ("cargo build; echo done", false),
        ("make build", false),
    ] {
        assert_eq!(
            condense(command, &progress).is_some(),
            condenses,
            "{command}"
        );
    }
    let status = output(&["On branch main", "Untracked files:"], "\tfile{}.txt", 20);
    for (command, condenses) in [
        ("git status", true),
        ("git -C repo status", true),
        ("git status --porcelain", false),
        ("git status -sb", false),
    ] {
        assert_eq!(condense(command, &status).is_some(), condenses, "{command}");
    }
    let log = output(&[], "commit 0123456789abcdef{}", 20);
    for (command, condenses) in [
        ("git log -5", true),
        ("git log --format=%H", false),
        ("git log --oneline", false),
        ("git log -p", false),
    ] {
        assert_eq!(condense(command, &log).is_some(), condenses, "{command}");
    }
    let short = output(&[], "   Compiling crate{} v0.1.0", 3);
    assert_eq!(condense("cargo build", &short), None, "a short output");
}

#[test]
fn git_status_lists_each_section_by_its_short_codes() {
    let text = [
        "On branch main",
        "Your branch is ahead of 'origin/main' by 2 commits.",
        "  (use \"git push\" to publish your local commits)",
        "",
        "Changes to be committed:",
        "  (use \"git restore --staged <file>...\" to unstage)",
        "\tnew file:   src/new.rs",
        "\trenamed:    a.rs -> b.rs",
        "",
        "Changes not staged for commit:",
        "  (use \"git add <file>...\" to update what will be committed)",
        "\tmodified:   src/lib.rs",
        "\tdeleted:    old.rs",
        "",
        "Untracked files:",
        "  (use \"git add <file>...\" to include in what will be committed)",
        "\tnotes.txt",
        "\tscratch/",
        "",
    ]
    .join("\n");
    assert_eq!(
        condense("git status", &text),
        Some(condensed(
            "git status",
            "On branch main\nYour branch is ahead of 'origin/main' by 2 commits.\n\
             staged (2): A src/new.rs, R a.rs -> b.rs\n\
             unstaged (2): M src/lib.rs, D old.rs\n\
             untracked (2): notes.txt, scratch/"
        ))
    );
}

#[test]
fn git_log_reads_one_line_per_commit() {
    let mut lines = Vec::new();
    for (sha, author, subject) in [
        (
            "1111111aaaa",
            "Ada Lovelace <ada@example.com>",
            "Add the engine",
        ),
        (
            "2222222bbbb",
            "Alan Turing <alan@example.com>",
            "Fix the tape",
        ),
        (
            "3333333cccc",
            "Grace Hopper <grace@example.com>",
            "Find the bug",
        ),
    ] {
        lines.extend([
            format!("commit {sha}"),
            format!("Author: {author}"),
            "Date:   Mon Dec 7 10:00:00 2026 +0000".to_string(),
            String::new(),
            format!("    {subject}"),
            String::new(),
            "    The body explains why.".to_string(),
            String::new(),
        ]);
    }
    assert_eq!(
        condense("git log -3", &lines.join("\n")),
        Some(condensed(
            "git log",
            "1111111aa Dec 7 2026 Ada Lovelace: Add the engine\n\
             2222222bb Dec 7 2026 Alan Turing: Fix the tape\n\
             3333333cc Dec 7 2026 Grace Hopper: Find the bug"
        ))
    );
}

#[test]
fn a_diffstat_keeps_each_path_and_count_and_the_total() {
    let mut lines: Vec<String> = (0..16)
        .map(|at| format!(" src/file{at}.rs | {} ++++++----", at + 1))
        .collect();
    lines.push(" 16 files changed, 80 insertions(+), 56 deletions(-)".to_string());
    let files: Vec<String> = (0..16)
        .map(|at| format!("src/file{at}.rs {}", at + 1))
        .collect();
    assert_eq!(
        condense("git diff --stat HEAD~3", &lines.join("\n")),
        Some(condensed(
            "git diff --stat",
            &format!(
                "files (16): {}\n16 files changed, 80 insertions(+), 56 deletions(-)",
                files.join(", ")
            )
        ))
    );
}

#[test]
fn a_push_drops_its_transfer_progress() {
    let text = [
        "Enumerating objects: 15, done.",
        "Counting objects: 100% (15/15), done.",
        "Delta compression using up to 8 threads",
        "Compressing objects: 100% (8/8), done.",
        "Writing objects: 100% (8/8), 1.20 KiB | 1.20 MiB/s, done.",
        "Total 8 (delta 6), reused 0 (delta 0), pack-reused 0",
        "remote: Resolving deltas: 100% (6/6), completed with 6 local objects.",
        "remote: ",
        "remote: Create a pull request for 'topic' on GitHub by visiting:",
        "remote:      https://github.com/example/repo/pull/new/topic",
        "remote: ",
        "To github.com:example/repo.git",
        " * [new branch]      topic -> topic",
        "branch 'topic' set up to track 'origin/topic'.",
        "",
    ]
    .join("\n");
    assert_eq!(
        condense("git push -u origin topic", &text),
        Some(condensed(
            "git push",
            "remote: \nremote: Create a pull request for 'topic' on GitHub by visiting:\n\
             remote:      https://github.com/example/repo/pull/new/topic\nremote: \n\
             To github.com:example/repo.git\n * [new branch]      topic -> topic\n\
             branch 'topic' set up to track 'origin/topic'."
        ))
    );
}

#[test]
fn an_install_keeps_its_summary_and_errors_and_counts_its_warnings() {
    let text = output(
        &[
            "npm warn deprecated inflight@1.0.6: This module is not supported",
            "npm warn deprecated glob@7.2.3: Glob versions prior to v9 are no longer supported",
            "npm warn deprecated inflight@1.0.6: This module is not supported",
            "",
            "added 312 packages, and audited 313 packages in 9s",
            "",
            "48 packages are looking for funding",
            "  run `npm fund` for details",
            "",
            "found 0 vulnerabilities",
        ],
        "reify:pkg{}: timing reifyNode Completed",
        10,
    );
    assert_eq!(
        condense("npm install", &text),
        Some(condensed(
            "install",
            "added 312 packages, and audited 313 packages in 9s\n\
             48 packages are looking for funding\n\
             \x20\x20run `npm fund` for details\n\
             found 0 vulnerabilities\n\
             [3 warning lines]\n\
             \x20\x20npm warn deprecated inflight@1.0.6: This module is not supported\n\
             \x20\x20npm warn deprecated glob@7.2.3: Glob versions prior to v9 are no longer supported"
        ))
    );
}

#[test]
fn a_build_keeps_its_errors_whole_and_counts_its_progress() {
    let mut lines: Vec<String> = (0..14)
        .map(|at| format!("   Compiling crate{at} v0.1.0"))
        .collect();
    lines.extend(
        [
            "error[E0308]: mismatched types",
            "  --> src/lib.rs:3:5",
            "   |",
            "3  |     1u8",
            "   |     ^^^ expected `u32`, found `u8`",
            "",
            "error: could not compile `app` (lib) due to 1 previous error",
        ]
        .map(str::to_string),
    );
    assert_eq!(
        condense("cargo build", &lines.join("\n")),
        Some(condensed(
            "cargo build",
            "[14 progress lines]\nerror[E0308]: mismatched types\n  --> src/lib.rs:3:5\n   |\n\
             3  |     1u8\n   |     ^^^ expected `u32`, found `u8`\n\
             error: could not compile `app` (lib) due to 1 previous error"
        ))
    );
}
