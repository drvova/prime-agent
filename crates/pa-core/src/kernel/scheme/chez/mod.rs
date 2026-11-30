//! The kernel's Chez Scheme front end: Steel cells run on embedded Chez
//! (`pa-chez`).
//!
//! A cell is read with Steel's reader ([`super::reader`]), written back as
//! Chez text ([`translate`]) and run in a session's sandbox under the cell
//! protocol of the compatibility prelude (`prelude.ss`): each top-level
//! expression's value is noted, and the cell's result is the last one that
//! is not void, rendered by the prelude, as Steel's cell shows it. The
//! sandbox exposes the names `whitelist.txt` lists and nothing else; the
//! prelude is evaluated in it before the first cell.
//!
//! Phase 1 of the move to Chez: the differential harness ([`super::diff`])
//! is the only caller. The compatibility runtime (Steel's printer, error
//! shapes, keyword `define`, immutable hashes and builtins) grows in the
//! prelude; the kernel's own functions are not bound yet.

#[cfg(test)]
mod tests;
mod translate;

use pa_chez::{Activation, CancelToken, CellOutcome, Sandbox};

pub(crate) use translate::{translate, TopLevel, Untranslatable};

/// The compatibility prelude: Scheme evaluated in each sandbox before its
/// first cell.
const PRELUDE: &str = include_str!("prelude.ss");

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
        let mut sandbox = Sandbox::new(activation, &whitelist(), &[])?;
        let loaded = sandbox.run_cell(activation, PRELUDE, &CancelToken::new());
        match loaded.outcome {
            CellOutcome::Value(_) => Ok(Self { sandbox }),
            CellOutcome::Raised(text) | CellOutcome::HeapCapExceeded(text) => {
                Err(anyhow::anyhow!("the Chez prelude failed to load: {text}"))
            }
            CellOutcome::Cancelled => Err(anyhow::anyhow!("the Chez prelude was cancelled")),
        }
    }

    /// Runs one Steel cell in the session: its definitions persist for the
    /// next.
    ///
    /// # Errors
    /// The cell cannot be written as Chez text ([`Untranslatable`]). A cell
    /// Steel's reader refuses is not one: it is run as the error it raises.
    pub(crate) fn run(
        &mut self,
        activation: &Activation,
        source: &str,
        cancel: &CancelToken,
    ) -> Result<ChezCell, Untranslatable> {
        let forms = match translate(source) {
            Ok(forms) => forms,
            Err(Untranslatable::Read(error)) => {
                return Ok(ChezCell {
                    result: None,
                    output: String::new(),
                    error_output: String::new(),
                    error: Some(error.to_string()),
                });
            }
            Err(Untranslatable::TooDeep) => return Err(Untranslatable::TooDeep),
        };
        let mut program = String::from("(%cell-begin!)\n");
        for form in forms {
            match form {
                TopLevel::Definition(text) => program.push_str(&text),
                TopLevel::Expression(text) => {
                    program.push_str("(%cell-value! ");
                    program.push_str(&text);
                    program.push(')');
                }
            }
            program.push('\n');
        }
        program.push_str("(%cell-result)");
        let report = self.sandbox.run_cell(activation, &program, cancel);
        let (result, error) = match report.outcome {
            CellOutcome::Value(written) => (written_bytes(&written), None),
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

/// The text of the bytevector `%cell-result` returns, from Chez's written
/// form of it (`#vu8(104 105)`); `#f` and anything else is no result.
fn written_bytes(written: &str) -> Option<String> {
    let inner = written.strip_prefix("#vu8(")?.strip_suffix(')')?;
    let bytes: Option<Vec<u8>> = inner
        .split_whitespace()
        .map(|byte| byte.parse().ok())
        .collect();
    Some(String::from_utf8_lossy(&bytes?).into_owned())
}
