//! Secret masking: credential-shaped values in what a cell hands back to the
//! model (its output, value, error and their context) are replaced with
//! `[REDACTED:<kind>]` before the tool result is composed, so neither the
//! model's context nor the transcript that stores the result holds them.
//! Only the text returned is changed: files, commands and the cell's own
//! values are untouched. The pass is on unless the global settings say
//! `"maskSecrets": false`.

use std::collections::BTreeMap;
use std::sync::{Arc, LazyLock, Mutex};

use regex::{Captures, Regex};

use crate::auth::{AuthCredential, AuthStorage};

use super::ExecuteResult;

/// A credential value shorter than this is never masked exactly: a short
/// string would mask ordinary words.
const KNOWN_VALUE_MIN_CHARS: usize = 9;

/// The kinds of secret the pass masks; each names its `[REDACTED:<kind>]`
/// marker and its adoption count.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum SecretKind {
    /// A credential this process holds (auth.json), matched exactly.
    Credential,
    /// A PEM private key block.
    PrivateKey,
    /// An AWS access key id.
    Aws,
    /// A GitHub token.
    Github,
    /// An `sk-` API key (`OpenAI`, Anthropic and the providers that copy them).
    ApiKey,
    /// A Slack token.
    Slack,
    /// A Google API key.
    Google,
    /// A JSON Web Token.
    Jwt,
    /// The value of an env-style `NAME=value` line whose name says secret.
    Env,
}

impl SecretKind {
    /// The marker's kind, as in `[REDACTED:github]`.
    #[must_use]
    pub const fn label(self) -> &'static str {
        match self {
            Self::Credential => "credential",
            Self::PrivateKey => "private_key",
            Self::Aws => "aws",
            Self::Github => "github",
            Self::ApiKey => "api_key",
            Self::Slack => "slack",
            Self::Google => "google",
            Self::Jwt => "jwt",
            Self::Env => "env",
        }
    }

    /// The adoption property this kind counts into (`agent secret masking`).
    #[must_use]
    pub const fn telemetry_property(self) -> &'static str {
        match self {
            Self::Credential => "secret_masked_credential_count",
            Self::PrivateKey => "secret_masked_private_key_count",
            Self::Aws => "secret_masked_aws_count",
            Self::Github => "secret_masked_github_count",
            Self::ApiKey => "secret_masked_api_key_count",
            Self::Slack => "secret_masked_slack_count",
            Self::Google => "secret_masked_google_count",
            Self::Jwt => "secret_masked_jwt_count",
            Self::Env => "secret_masked_env_count",
        }
    }
}

/// How many values one cell result had masked, by kind.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct MaskCounts(BTreeMap<SecretKind, u64>);

impl MaskCounts {
    /// Every masked value, of any kind.
    #[must_use]
    pub fn total(&self) -> u64 {
        self.0.values().sum()
    }

    /// The masked values by kind (kinds that masked nothing left out).
    pub fn by_kind(&self) -> impl Iterator<Item = (SecretKind, u64)> + '_ {
        self.0.iter().map(|(kind, count)| (*kind, *count))
    }

    /// Count `count` more values of `kind`.
    pub(crate) fn add(&mut self, kind: SecretKind, count: u64) {
        *self.0.entry(kind).or_default() += count;
    }
}

/// Told the counts of each cell result that had something masked (counts
/// only: never a value).
pub type MaskObserver = Arc<dyn Fn(&MaskCounts) + Send + Sync>;

/// One session's secret masking: the credential store whose values are
/// masked exactly, and the observer of what was masked.
pub struct SecretMasking {
    credentials: Option<Arc<tokio::sync::Mutex<AuthStorage>>>,
    /// The credential values last read: a result composed while the store is
    /// busy (a refresh holds it) masks these instead of waiting for it.
    last_read: Mutex<Vec<String>>,
    on_masked: Option<MaskObserver>,
}

impl SecretMasking {
    #[must_use]
    pub fn new(
        credentials: Option<Arc<tokio::sync::Mutex<AuthStorage>>>,
        on_masked: Option<MaskObserver>,
    ) -> Self {
        Self {
            credentials,
            last_read: Mutex::new(Vec::new()),
            on_masked,
        }
    }

    /// The credential values to mask exactly, longest first (a value that
    /// contains another is masked whole). Read afresh when the store is free;
    /// never waits on it.
    fn known_values(&self) -> Vec<String> {
        let mut last_read = self
            .last_read
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(storage) = self
            .credentials
            .as_ref()
            .and_then(|credentials| credentials.try_lock().ok())
        else {
            return last_read.clone();
        };
        let data = storage.get_all();
        drop(storage);
        let mut values: Vec<String> = data
            .keys()
            .iter()
            .filter_map(|id| data.credential(id))
            .flat_map(|credential| match credential {
                AuthCredential::ApiKey { key, .. } => vec![Some(key)],
                AuthCredential::McpStaticToken { bearer, .. } => vec![Some(bearer)],
                AuthCredential::Oauth {
                    access, refresh, ..
                } => vec![Some(access), refresh],
                AuthCredential::TokenExchange {
                    refresh, access, ..
                } => vec![Some(refresh), access],
            })
            .flatten()
            .filter(|value| value.chars().count() >= KNOWN_VALUE_MIN_CHARS)
            .collect();
        values.sort_by_key(|value| std::cmp::Reverse(value.len()));
        values.dedup();
        last_read.clone_from(&values);
        values
    }

    /// Mask the parts of `result` the model reads, in place, and report the
    /// counts to the observer when anything was masked.
    pub(crate) fn apply(&self, result: &mut ExecuteResult) -> MaskCounts {
        let known = self.known_values();
        let mut counts = MaskCounts::default();
        let error = result.error.as_mut();
        let (evalue, traceback) = match error {
            Some(error) => (
                Some(&mut error.evalue),
                error.traceback.iter_mut().collect(),
            ),
            None => (None, Vec::new()),
        };
        let texts = [&mut result.stdout, &mut result.stderr]
            .into_iter()
            .chain(result.result.as_mut())
            .chain(result.background_output.as_mut())
            .chain(result.error_context.as_mut())
            .chain(evalue)
            .chain(traceback);
        for text in texts {
            if let Some(masked) = mask(text, &known, &mut counts) {
                *text = masked;
            }
        }
        if counts.total() > 0 {
            if let Some(on_masked) = &self.on_masked {
                on_masked(&counts);
            }
        }
        counts
    }
}

/// The pattern set: the specific token shapes, then env-style lines whose
/// name says secret. One alternation, so the text is scanned once and a
/// value is masked as the leftmost shape it matches.
static SECRET_PATTERNS: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"(?P<private_key>-----BEGIN[A-Z ]*PRIVATE KEY-----[\s\S]*?-----END[A-Z ]*PRIVATE KEY-----)",
        r"|(?P<aws>\b(?:AKIA|ASIA)[0-9A-Z]{16}\b)",
        r"|(?P<github>\b(?:gh[pousr]_[A-Za-z0-9]{36,}|github_pat_[A-Za-z0-9_]{22,})\b)",
        r"|(?P<slack>\bxox[baprs]-[A-Za-z0-9-]{10,})",
        r"|(?P<google>\bAIza[0-9A-Za-z_-]{35})",
        r"|(?P<api_key>\bsk-[A-Za-z0-9_-]{20,})",
        r"|(?P<jwt>\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{10,})",
        // `NAME=value` at a line's start (after `export`), no space around
        // `=`, where one of NAME's `_`-separated words says secret; a value
        // that reads another variable (`$`) or is a marker (`[`) stays.
        r"|(?m:(?P<env_name>^[ \t]*(?:export[ \t]+)?(?:[A-Za-z0-9]+_)*",
        r"(?i:secrets?|tokens?|passwords?|passwd|api_?key|access_?key|private_?key|credentials?)",
        r"(?:_[A-Za-z0-9]+)*=)",
        r#"(?P<env_value>"[^"\n]+"|'[^'\n]+'|[^\s"'$\[]\S*))"#,
    ))
    .expect("the secret patterns compile")
});

/// `text` with every secret-like value replaced by its `[REDACTED:<kind>]`
/// marker, counted into `counts`; `None` when nothing was masked. `known` is
/// matched exactly first, longest first.
#[must_use]
pub(crate) fn mask(text: &str, known: &[String], counts: &mut MaskCounts) -> Option<String> {
    let mut owned: Option<String> = None;
    for value in known {
        let current = owned.as_deref().unwrap_or(text);
        let found = current.matches(value.as_str()).count();
        if found > 0 {
            counts.add(SecretKind::Credential, found as u64);
            owned = Some(current.replace(value.as_str(), "[REDACTED:credential]"));
        }
    }
    let current = owned.as_deref().unwrap_or(text);
    if !SECRET_PATTERNS.is_match(current) {
        return owned;
    }
    let mut masked_any = false;
    let replaced = SECRET_PATTERNS.replace_all(current, |captures: &Captures<'_>| {
        let whole = &captures[0];
        if let Some(name) = captures.name("env_name") {
            masked_any = true;
            counts.add(SecretKind::Env, 1);
            return format!("{}[REDACTED:env]", name.as_str());
        }
        let kind = [
            ("private_key", SecretKind::PrivateKey),
            ("aws", SecretKind::Aws),
            ("github", SecretKind::Github),
            ("slack", SecretKind::Slack),
            ("google", SecretKind::Google),
            ("api_key", SecretKind::ApiKey),
            ("jwt", SecretKind::Jwt),
        ]
        .into_iter()
        .find_map(|(group, kind)| captures.name(group).map(|_| kind));
        match kind {
            // An `sk-` slug with no digit is a word, not a key (`sk-learn-...`).
            Some(SecretKind::ApiKey) if !whole.bytes().any(|byte| byte.is_ascii_digit()) => {
                whole.to_string()
            }
            Some(kind) => {
                masked_any = true;
                counts.add(kind, 1);
                format!("[REDACTED:{}]", kind.label())
            }
            None => whole.to_string(),
        }
    });
    if masked_any {
        Some(replaced.into_owned())
    } else {
        owned
    }
}

#[cfg(test)]
mod tests;
