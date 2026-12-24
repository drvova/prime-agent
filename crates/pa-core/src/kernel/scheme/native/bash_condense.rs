//! Condensed outputs of the commands whose output is mostly progress and
//! decoration: `git status`, `git log`, `git diff --stat`, `git push` and
//! `git pull`; `npm`, `pnpm` and `yarn` installs; and `cargo build`,
//! `check` and `clippy` (a test run gets its typed summary instead,
//! `super::summary`).
//!
//! A waited command whose whole script is one of those, in the form people
//! read (not `--porcelain`, `--format` or `-p`), and whose output runs past
//! [`MIN_LINES`] lines, returns the condensed text as its `'output`, under a
//! header naming the whole output's `out:<id>` handle and with `'condensed`
//! naming the command. The whole output is kept in the session's spill store
//! first: a session without one keeps the output as it was. Each condenser
//! keeps every error line; what it drops is progress, hints and repetition.

#[cfg(test)]
#[path = "bash_condense_tests.rs"]
mod tests;

use std::sync::LazyLock;

use fancy_regex::Regex;

/// Outputs shorter than this are returned as they are.
const MIN_LINES: usize = 12;
/// Entries a condensed list shows before it counts the rest.
const SHOWN_ENTRIES: usize = 30;
/// Warning blocks a condensed build shows before it counts the rest.
const SHOWN_WARNINGS: usize = 5;

/// One condensed output.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Condensed {
    /// The command it condensed, as the result's `'condensed` names it.
    pub(super) kind: &'static str,
    /// The condensed text, without its header.
    pub(super) text: String,
}

/// Compile one of this module's own patterns.
fn pattern(source: &str) -> Regex {
    Regex::new(source).unwrap_or_else(|error| panic!("the pattern {source:?} is invalid: {error}"))
}

fn is_match(regex: &Regex, line: &str) -> bool {
    regex.is_match(line).unwrap_or(false)
}

static ANSI: LazyLock<Regex> = LazyLock::new(|| pattern(r"\x1b\[[0-9;?]*[ -/]*[@-~]"));
/// Shell syntax that makes a script more than one plain command.
static COMPOUND: LazyLock<Regex> = LazyLock::new(|| pattern(r"[|;<>`]|&&|\$\(|\n"));
/// A leading `cd <dir> &&`.
static CD_PREFIX: LazyLock<Regex> = LazyLock::new(|| pattern(r"^\s*cd\s+\S+\s*&&\s*"));

/// The condenser a command's output goes through.
type Condenser = fn(&[&str]) -> Option<String>;

/// Which condenser `command` takes, and the name its result carries; `None`
/// for any other command, a compound script, or a machine-read form.
fn condenser(command: &str) -> Option<(&'static str, Condenser)> {
    let command = CD_PREFIX.replace(command, "");
    if is_match(&COMPOUND, &command) {
        return None;
    }
    let words: Vec<&str> = command.split_whitespace().collect();
    let (&program, rest) = words.split_first()?;
    match program {
        "git" => git(rest),
        "npm" | "pnpm" | "yarn" => {
            let installs = match rest.first().copied() {
                None => program == "yarn",
                Some(sub) => matches!(sub, "install" | "i" | "ci" | "add"),
            };
            installs.then_some(("install", install as Condenser))
        }
        "cargo" => {
            let sub = rest.iter().find(|word| !word.starts_with('+'))?;
            matches!(*sub, "build" | "b" | "check" | "c" | "clippy")
                .then_some(("cargo build", cargo_build as Condenser))
        }
        _ => None,
    }
}

/// The git subcommand's condenser: its options before it (`-C dir`,
/// `-c key=value`) skipped.
fn git(words: &[&str]) -> Option<(&'static str, Condenser)> {
    let mut at = 0;
    while let Some(word) = words.get(at) {
        match *word {
            "-C" | "-c" => at += 2,
            option if option.starts_with('-') => at += 1,
            _ => break,
        }
    }
    let (&sub, args) = words.get(at..)?.split_first()?;
    let has = |prefixes: &[&str]| {
        args.iter()
            .any(|arg| prefixes.iter().any(|prefix| arg.starts_with(prefix)))
    };
    match sub {
        "status" => {
            let machine = has(&["--porcelain", "--short", "-z"])
                || args
                    .iter()
                    .any(|arg| !arg.starts_with("--") && arg.starts_with('-') && arg.contains('s'));
            (!machine).then_some(("git status", git_status as Condenser))
        }
        "log" => {
            let shaped = has(&[
                "--format",
                "--pretty",
                "--oneline",
                "-p",
                "--patch",
                "--stat",
                "--name-",
                "--graph",
                "-L",
            ]);
            (!shaped).then_some(("git log", git_log as Condenser))
        }
        "diff" => (has(&["--stat"]) && !has(&["-p", "--patch"]))
            .then_some(("git diff --stat", git_diff_stat as Condenser)),
        "push" => Some(("git push", git_transfer as Condenser)),
        "pull" => Some(("git pull", git_transfer as Condenser)),
        _ => None,
    }
}

/// The condensed form of `command`'s `output`, when the command is one this
/// module condenses, its output is long enough to be worth it, and the
/// condensed text is shorter.
pub(super) fn condense(command: &str, output: &str) -> Option<Condensed> {
    let (kind, condenser) = condenser(command)?;
    let plain = ANSI.replace_all(output, "");
    let lines: Vec<&str> = plain.lines().collect();
    if lines.len() < MIN_LINES {
        return None;
    }
    let text = condenser(&lines)?;
    (text.len() < plain.len()).then_some(Condensed { kind, text })
}

/// `entries` as one line under `label`, the ones past [`SHOWN_ENTRIES`] counted.
fn listed(label: &str, entries: &[String]) -> String {
    let shown = entries
        .iter()
        .take(SHOWN_ENTRIES)
        .map(String::as_str)
        .collect::<Vec<_>>()
        .join(", ");
    let more = entries.len().saturating_sub(SHOWN_ENTRIES);
    let more = if more > 0 {
        format!(" (+{more} more)")
    } else {
        String::new()
    };
    format!("{label} ({}): {shown}{more}", entries.len())
}

/// The long status's states, by the letter its short form prints.
const STATUS_CODES: [(&str, &str); 12] = [
    ("new file:", "A"),
    ("modified:", "M"),
    ("deleted:", "D"),
    ("renamed:", "R"),
    ("copied:", "C"),
    ("typechange:", "T"),
    ("both modified:", "UU"),
    ("both added:", "AA"),
    ("both deleted:", "DD"),
    ("added by us:", "AU"),
    ("added by them:", "UA"),
    ("deleted by them:", "UD"),
];

fn git_status(lines: &[&str]) -> Option<String> {
    let mut head = Vec::new();
    let mut sections: Vec<(&str, Vec<String>)> = Vec::new();
    for line in lines {
        let section = match *line {
            "Changes to be committed:" => Some("staged"),
            "Changes not staged for commit:" => Some("unstaged"),
            "Untracked files:" => Some("untracked"),
            "Unmerged paths:" => Some("unmerged"),
            _ => None,
        };
        if let Some(section) = section {
            sections.push((section, Vec::new()));
        } else if let Some(entry) = line.strip_prefix('\t') {
            let entry = entry.trim();
            let coded = STATUS_CODES.iter().find_map(|(state, code)| {
                entry
                    .strip_prefix(state)
                    .map(|path| format!("{code} {}", path.trim()))
            });
            match sections.last_mut() {
                Some((_, entries)) => entries.push(coded.unwrap_or_else(|| entry.to_string())),
                None => head.push(entry.to_string()),
            }
        } else if !line.trim().is_empty() && !line.trim_start().starts_with("(use ") {
            head.push((*line).to_string());
        }
    }
    if sections.is_empty() {
        return None;
    }
    head.extend(
        sections
            .iter()
            .map(|(label, entries)| listed(label, entries)),
    );
    Some(head.join("\n"))
}

static COMMIT: LazyLock<Regex> = LazyLock::new(|| pattern(r"^commit ([0-9a-f]{7,})"));

fn git_log(lines: &[&str]) -> Option<String> {
    struct Commit {
        sha: String,
        author: String,
        date: String,
        subject: Option<String>,
    }
    let mut commits: Vec<Commit> = Vec::new();
    for line in lines {
        if let Ok(Some(found)) = COMMIT.captures(line) {
            let sha = found.get(1).map_or("", |sha| sha.as_str());
            commits.push(Commit {
                sha: sha.chars().take(9).collect(),
                author: String::new(),
                date: String::new(),
                subject: None,
            });
            continue;
        }
        let Some(commit) = commits.last_mut() else {
            continue;
        };
        if let Some(author) = line.strip_prefix("Author:") {
            let author = author.trim();
            commit.author = author
                .split_once(" <")
                .map_or(author, |(name, _email)| name)
                .to_string();
        } else if let Some(date) = line.strip_prefix("Date:") {
            let parts: Vec<&str> = date.split_whitespace().collect();
            // `Mon Dec 7 10:00:00 2026 +0000` reads as `Dec 7 2026`.
            commit.date = match parts.as_slice() {
                [_day, month, date, _time, year, ..] => format!("{month} {date} {year}"),
                _ => parts.join(" "),
            };
        } else if commit.subject.is_none() && line.starts_with("    ") && !line.trim().is_empty() {
            commit.subject = Some(line.trim().to_string());
        }
    }
    if commits.is_empty() {
        return None;
    }
    Some(
        commits
            .iter()
            .map(|commit| {
                format!(
                    "{} {} {}: {}",
                    commit.sha,
                    commit.date,
                    commit.author,
                    commit.subject.as_deref().unwrap_or("")
                )
            })
            .collect::<Vec<_>>()
            .join("\n"),
    )
}

/// One `path | count +-` line of a diffstat.
static STAT_LINE: LazyLock<Regex> =
    LazyLock::new(|| pattern(r"^\s*(\S.*?)\s+\|\s+(\d+|Bin [^+-]*)\s*[+-]*\s*$"));
static STAT_TOTAL: LazyLock<Regex> = LazyLock::new(|| pattern(r"^\s*\d+ files? changed"));

fn git_diff_stat(lines: &[&str]) -> Option<String> {
    let files: Vec<String> = lines
        .iter()
        .filter_map(|line| STAT_LINE.captures(line).ok().flatten())
        .map(|found| {
            let path = found.get(1).map_or("", |path| path.as_str());
            let count = found.get(2).map_or("", |count| count.as_str().trim());
            format!("{path} {count}")
        })
        .collect();
    if files.is_empty() {
        return None;
    }
    let mut condensed = vec![listed("files", &files)];
    condensed.extend(
        lines
            .iter()
            .filter(|line| is_match(&STAT_TOTAL, line))
            .map(|line| line.trim().to_string()),
    );
    Some(condensed.join("\n"))
}

/// The progress lines a push or a pull prints while it transfers.
static TRANSFER_PROGRESS: LazyLock<Regex> = LazyLock::new(|| {
    pattern(concat!(
        r"^(?:remote: )?(?:Enumerating|Counting|Compressing|Writing|Receiving|Resolving|",
        r"Total|Delta compression|Unpacking|Updating files|Checking connectivity)\b"
    ))
});

fn git_transfer(lines: &[&str]) -> Option<String> {
    let mut kept = Vec::new();
    let mut stat = Vec::new();
    let mut dropped = 0usize;
    for line in lines {
        if is_match(&TRANSFER_PROGRESS, line) || line.trim().is_empty() {
            dropped += 1;
        } else if let Ok(Some(found)) = STAT_LINE.captures(line) {
            stat.push(found.get(1).map_or("", |path| path.as_str()).to_string());
        } else {
            kept.push((*line).to_string());
        }
    }
    if dropped == 0 && stat.is_empty() {
        return None;
    }
    if !stat.is_empty() {
        kept.push(listed("files", &stat));
    }
    Some(kept.join("\n"))
}

/// A line that reports an error, whatever the tool.
static ERROR_LINE: LazyLock<Regex> = LazyLock::new(|| {
    pattern(r"(?i)^(?:npm (?:ERR!|error)|ERR_PNPM|error\b|.*\berror\b:|\s*ERR!)|\bERESOLVE\b")
});
static WARNING_LINE: LazyLock<Regex> =
    LazyLock::new(|| pattern(r"(?i)^(?:npm (?:WARN|warn)|\s*WARN\b|warning\b)"));
/// The lines an install ends with: what it added, removed or found.
static INSTALL_SUMMARY: LazyLock<Regex> = LazyLock::new(|| {
    pattern(concat!(
        r"(?i)^\s*(?:added|removed|changed|updated|up to date|audited|found \d+|",
        r"\d+ (?:packages?|vulnerabilit)|packages:|done in|dependencies:|devDependencies:|",
        r"[+-] \S+ \S+$|run `npm|success\b|lockfile)"
    ))
});

fn install(lines: &[&str]) -> Option<String> {
    let mut kept = Vec::new();
    let mut warnings = Vec::new();
    for line in lines {
        if is_match(&ERROR_LINE, line) || is_match(&INSTALL_SUMMARY, line) {
            kept.push((*line).to_string());
        } else if is_match(&WARNING_LINE, line) {
            warnings.push(line.trim());
        }
    }
    if !warnings.is_empty() {
        let mut distinct: Vec<&str> = Vec::new();
        for warning in &warnings {
            if !distinct.contains(warning) {
                distinct.push(warning);
            }
        }
        kept.push(format!("[{} warning lines]", warnings.len()));
        kept.extend(
            distinct
                .iter()
                .take(3)
                .map(|warning| format!("  {warning}")),
        );
    }
    (!kept.is_empty()).then(|| kept.join("\n"))
}

/// Cargo's per-crate progress lines.
static CARGO_PROGRESS: LazyLock<Regex> = LazyLock::new(|| {
    pattern(concat!(
        r"^\s*(?:Compiling|Checking|Downloaded|Downloading|Fresh|Blocking|Updating|Locking|",
        r"Adding|Documenting|Running|Building|Packaging|Unpacking)\b"
    ))
});
/// The first line of one diagnostic.
static DIAGNOSTIC: LazyLock<Regex> = LazyLock::new(|| pattern(r"^(error|warning)(?:\[\w+\])?:"));

fn cargo_build(lines: &[&str]) -> Option<String> {
    let mut kept = Vec::new();
    let mut progress = 0usize;
    let mut warnings = 0usize;
    let mut at = 0;
    while let Some(line) = lines.get(at) {
        if is_match(&CARGO_PROGRESS, line) {
            progress += 1;
            at += 1;
            continue;
        }
        let Ok(Some(diagnostic)) = DIAGNOSTIC.captures(line) else {
            if !line.trim().is_empty() {
                kept.push((*line).to_string());
            }
            at += 1;
            continue;
        };
        // A diagnostic runs to the blank line after it.
        let end = lines[at..]
            .iter()
            .position(|line| line.trim().is_empty())
            .map_or(lines.len(), |offset| at + offset);
        let warning = diagnostic
            .get(1)
            .is_some_and(|kind| kind.as_str() == "warning");
        // A summary (`warning: `x` generated 3 warnings`) is one line.
        let block = &lines[at..end];
        if warning && block.len() > 1 {
            warnings += 1;
            if warnings <= SHOWN_WARNINGS {
                kept.extend(block.iter().map(|line| (*line).to_string()));
            }
        } else {
            kept.extend(block.iter().map(|line| (*line).to_string()));
        }
        at = end + 1;
    }
    if progress == 0 && warnings <= SHOWN_WARNINGS {
        return None;
    }
    let mut condensed = vec![format!("[{progress} progress lines]")];
    if warnings > SHOWN_WARNINGS {
        condensed.push(format!(
            "[{} more warnings in the whole output]",
            warnings - SHOWN_WARNINGS
        ));
    }
    condensed.extend(kept);
    Some(condensed.join("\n"))
}
