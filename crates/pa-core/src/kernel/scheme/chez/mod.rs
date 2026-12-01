//! The kernel's Chez Scheme front end: Steel cells run on embedded Chez
//! (`pa-chez`).
//!
//! A cell is read with Steel's reader ([`super::reader`]), written back as
//! Chez text ([`translate`]) with what it references ([`scope`]), and run in
//! a session's sandbox under the cell protocol of the compatibility prelude
//! (`prelude/core.ss`): Steel's free-identifier check first, then each
//! top-level form in order; the cell's result is the last value that is not
//! void, and an error ends it, each rendered by the prelude as Steel's cell
//! shows it. The sandbox exposes the names `whitelist.txt` lists and nothing
//! else; the prelude is evaluated in it before the first cell.
//!
//! The differential harness ([`super::diff`]) is the only caller. The
//! compatibility runtime (Steel's printer, errors, definitions and values,
//! then its hashes and builtins) grows in the prelude; the kernel's own
//! functions are not bound yet.

#[cfg(test)]
mod hash_tests;
mod scope;
#[cfg(test)]
mod tests;
mod translate;

use std::fmt::Write as _;

use pa_chez::{Activation, CancelToken, CellOutcome, Sandbox};

pub(crate) use translate::{translate, Untranslatable};

/// The compatibility prelude: Scheme files evaluated in each sandbox before
/// its first cell, in this order. Each file says what it defines and what a
/// later file may extend; `names.ss` reads what the files before it defined,
/// so it stays last.
const PRELUDE: &[(&str, &str)] = &[
    ("core.ss", include_str!("prelude/core.ss")),
    ("print.ss", include_str!("prelude/print.ss")),
    ("errors.ss", include_str!("prelude/errors.ss")),
    ("define.ss", include_str!("prelude/define.ss")),
    ("hash.ss", include_str!("prelude/hash.ss")),
    ("json.ss", include_str!("prelude/json.ss")),
    ("checks.ss", include_str!("prelude/checks.ss")),
    ("numbers.ss", include_str!("prelude/numbers.ss")),
    ("lists.ss", include_str!("prelude/lists.ss")),
    ("strings.ss", include_str!("prelude/strings.ss")),
    ("names.ss", include_str!("prelude/names.ss")),
];

/// The names of Chez's `scheme-environment` a sandbox exposes; the file says
/// what is left out and why.
const WHITELIST: &str = include_str!("whitelist.txt");

/// The whitelisted names: every line of `whitelist.txt` that is not blank
/// or a `;` comment.
pub(crate) fn whitelist() -> Vec<&'static str> {
    WHITELIST
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty() && !line.starts_with(';'))
        .collect()
}

/// One session's Chez sandbox, with the prelude loaded.
pub(crate) struct ChezSession {
    sandbox: Sandbox,
}

/// What one cell did on Chez, as Steel's cell would show it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ChezCell {
    /// The last non-void value, rendered by the prelude.
    pub(crate) result: Option<String>,
    pub(crate) output: String,
    pub(crate) error_output: String,
    /// The error the cell ended with.
    pub(crate) error: Option<String>,
}

impl ChezSession {
    /// A fresh sandbox with the prelude evaluated in it.
    ///
    /// # Errors
    /// Chez could not boot or build the sandbox, or the prelude failed.
    pub(crate) fn new(activation: &Activation) -> anyhow::Result<Self> {
        let names = whitelist();
        let mut sandbox = Sandbox::new(activation, &names, &[])?;
        let mut declared = String::from("(%sandbox-names! '(");
        for name in &names {
            translate::write_symbol(name, &mut declared);
            declared.push(' ');
        }
        declared.push_str("))");
        let files = PRELUDE
            .iter()
            .copied()
            .chain([("the sandbox's names", declared.as_str())]);
        for (file, source) in files {
            let loaded = sandbox.run_cell(activation, source, &CancelToken::new());
            match loaded.outcome {
                CellOutcome::Value(_) => {}
                CellOutcome::Raised(text) | CellOutcome::HeapCapExceeded(text) => {
                    return Err(anyhow::anyhow!(
                        "the Chez prelude failed to load {file}: {text}"
                    ));
                }
                CellOutcome::Cancelled => {
                    return Err(anyhow::anyhow!("the Chez prelude was cancelled"));
                }
            }
        }
        Ok(Self { sandbox })
    }

    /// Runs one Steel cell in the session: its definitions persist for the
    /// next.
    ///
    /// # Errors
    /// The cell nests too deep to be written as Chez text
    /// ([`Untranslatable::TooDeep`]). A cell Steel's reader or compiler
    /// refuses is not one: it ends with the error Steel raises.
    pub(crate) fn run(
        &mut self,
        activation: &Activation,
        source: &str,
        cancel: &CancelToken,
    ) -> Result<ChezCell, Untranslatable> {
        let refused = |error: String| ChezCell {
            result: None,
            output: String::new(),
            error_output: String::new(),
            error: Some(error),
        };
        let translated = match translate(source) {
            Ok(translated) => translated,
            Err(Untranslatable::Read(error)) => {
                return Ok(refused(format!("Error: Parse: {error}")))
            }
            Err(Untranslatable::Refused(error)) => return Ok(refused(error)),
            Err(Untranslatable::TooDeep) => return Err(Untranslatable::TooDeep),
        };
        let symbols = |names: &mut dyn Iterator<Item = &str>, program: &mut String| {
            program.push_str(" '(");
            for name in names {
                translate::write_symbol(name, program);
                program.push(' ');
            }
            program.push(')');
        };
        let names = &translated.names;
        let mut program = String::from("(%cell-run '(");
        for reference in &names.references {
            program.push('(');
            translate::write_symbol(&reference.name, &mut program);
            for head in &reference.heads {
                program.push(' ');
                translate::write_symbol(head, &mut program);
            }
            program.push(')');
        }
        program.push(')');
        symbols(&mut names.defines.iter().map(String::as_str), &mut program);
        symbols(&mut names.macros.iter().map(String::as_str), &mut program);
        program.push_str(" '(");
        for form in &translated.forms {
            let _ = writeln!(program, "{form}");
        }
        program.push_str("))");
        let report = self.sandbox.run_cell(activation, &program, cancel);
        let (result, error) = match report.outcome {
            CellOutcome::Value(written) => match written_bytes(&written) {
                Some(reply) => match reply.split_at_checked(1) {
                    Some(("V", text)) => (Some(text.to_string()), None),
                    Some(("E", text)) => (None, Some(text.to_string())),
                    _ => (None, None),
                },
                None => (None, None),
            },
            CellOutcome::Raised(text) | CellOutcome::HeapCapExceeded(text) => (None, Some(text)),
            CellOutcome::Cancelled => (None, Some("the cell was stopped".to_string())),
        };
        Ok(ChezCell {
            result,
            output: report.output,
            error_output: report.error_output,
            error,
        })
    }
}

/// The text of the bytevector `%cell-run` returns, from Chez's written form
/// of it (`#vu8(86 104 105)`); anything else is no text.
fn written_bytes(written: &str) -> Option<String> {
    let inner = written.strip_prefix("#vu8(")?.strip_suffix(')')?;
    let bytes: Option<Vec<u8>> = inner
        .split_whitespace()
        .map(|byte| byte.parse().ok())
        .collect();
    Some(String::from_utf8_lossy(&bytes?).into_owned())
}
