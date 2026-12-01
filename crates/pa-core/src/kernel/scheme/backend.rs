//! The `kernelBackend` global setting: which engine a session's kernel is
//! built on ([`SchemeEngine`]).
//!
//! Unset, it is the build's default engine ([`SchemeEngine::default`]): Chez
//! where the build has it, Steel otherwise, without a notice (nothing was
//! asked for). `"steel"` stays selectable for one release. Compatibility
//! over refusal: a value this build does not know, or `"chez"` in a build
//! without the Chez engine, loads and runs on Steel, and the process's log
//! says so once (the daemon's log is its standard error).

use std::sync::Once;

use super::SchemeEngine;

/// Why the setting's engine is not the one a session gets.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Fallback {
    /// The value names no engine.
    Unknown(String),
    /// The value names Chez, which this build does not have.
    #[cfg(not(feature = "chez"))]
    ChezNotBuilt,
}

impl SchemeEngine {
    /// The engine the global settings' `kernelBackend` selects, the build's
    /// default when it is unset. A value that cannot be honoured is Steel,
    /// with a one-time notice.
    #[must_use]
    pub fn from_settings(settings: &crate::settings::SettingsManager) -> Self {
        let (engine, fallback) = resolve(settings.global_settings().kernel_backend.as_deref());
        match fallback {
            Some(Fallback::Unknown(value)) => {
                static UNKNOWN: Once = Once::new();
                UNKNOWN.call_once(|| {
                    eprintln!(
                        "kernel backend: unknown \"kernelBackend\": {value:?} (\"steel\" or \
                         \"chez\"); using steel"
                    );
                });
            }
            #[cfg(not(feature = "chez"))]
            Some(Fallback::ChezNotBuilt) => {
                static NOT_BUILT: Once = Once::new();
                NOT_BUILT.call_once(|| {
                    eprintln!(
                        "kernel backend: \"kernelBackend\": \"chez\" is not available in this \
                         build; using steel"
                    );
                });
            }
            None => {}
        }
        engine
    }

    /// The engine's name, as the setting and telemetry spell it.
    #[must_use]
    pub fn name(self) -> &'static str {
        match self {
            SchemeEngine::Steel => "steel",
            #[cfg(feature = "chez")]
            SchemeEngine::Chez => "chez",
        }
    }
}

/// The engine `setting` selects, and why it is not the one named.
fn resolve(setting: Option<&str>) -> (SchemeEngine, Option<Fallback>) {
    match setting.map(str::trim) {
        None | Some("") => (SchemeEngine::default(), None),
        Some("steel") => (SchemeEngine::Steel, None),
        #[cfg(feature = "chez")]
        Some("chez") => (SchemeEngine::Chez, None),
        #[cfg(not(feature = "chez"))]
        Some("chez") => (SchemeEngine::Steel, Some(Fallback::ChezNotBuilt)),
        Some(other) => (
            SchemeEngine::Steel,
            Some(Fallback::Unknown(other.to_string())),
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(feature = "chez")]
    #[test]
    fn unset_selects_chez() {
        assert_eq!(resolve(None), (SchemeEngine::Chez, None));
    }

    #[cfg(not(feature = "chez"))]
    #[test]
    fn unset_without_the_engine_selects_steel_quietly() {
        assert_eq!(resolve(None), (SchemeEngine::Steel, None));
    }

    #[test]
    fn steel_selects_steel() {
        assert_eq!(resolve(Some("steel")), (SchemeEngine::Steel, None));
    }

    #[cfg(feature = "chez")]
    #[test]
    fn chez_selects_chez() {
        assert_eq!(resolve(Some("chez")), (SchemeEngine::Chez, None));
    }

    #[cfg(not(feature = "chez"))]
    #[test]
    fn chez_without_the_engine_falls_back_to_steel() {
        assert_eq!(
            resolve(Some("chez")),
            (SchemeEngine::Steel, Some(Fallback::ChezNotBuilt))
        );
    }

    #[test]
    fn an_unknown_value_falls_back_to_steel() {
        assert_eq!(
            resolve(Some("guile")),
            (
                SchemeEngine::Steel,
                Some(Fallback::Unknown("guile".to_string()))
            )
        );
    }
}
