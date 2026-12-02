//! The `/effort` command dispatch: the session's thinking levels and their
//! descriptions, opened in the shared [`ChoicePicker`] or applied directly.
//!
//! The model's own levels come first. The standard levels its catalog entry
//! does not list follow, so a level the model supports before the catalog
//! catches up can still be picked: one applies as asked (`session.set_effort`
//! with `unlisted: true`), and a provider that rejects it answers its error.

use crate::choice_picker::ChoicePicker;

/// The picker row key of a standard level the model does not list.
pub(crate) const UNLISTED_KEY_PREFIX: &str = "unlisted:";

/// The description an unlisted level's row carries.
pub(crate) const UNLISTED_DESCRIPTION: &str = "Not listed for this model; sent as asked";

/// Whether a thinking-level switch keeps to the model's levels or applies one it does not list.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum EffortRequest {
    /// A level the model lists (the daemon clamps as ever).
    Listed,
    /// A standard level the model's catalog entry does not list, applied as asked.
    Unlisted,
}

/// Every standard thinking level, weakest to strongest.
pub(crate) fn standard_levels() -> impl Iterator<Item = &'static str> {
    pa_types::ai::thinking_levels::EXTENDED_THINKING_LEVELS
        .iter()
        .map(|level| level.wire_name())
}

/// The reasoning-level descriptions the TS selector lists under each level.
#[must_use]
pub fn level_description(level: &str) -> &'static str {
    match level {
        "off" => "No reasoning",
        "minimal" => "Very brief reasoning",
        "low" => "Light reasoning",
        "medium" => "Moderate reasoning",
        "high" => "Deep reasoning",
        "xhigh" => "Very deep reasoning",
        "max" => "Maximum reasoning",
        _ => "",
    }
}

/// The outcome of dispatching `/effort [level]`.
#[derive(Debug)]
pub(crate) enum EffortCommandOutcome {
    /// Open the picker over the session's levels and the unlisted ones.
    Open(ChoicePicker),
    /// The requested level is no standard level: the TS error, listing the standard ones.
    Unknown {
        requested: String,
        levels: Vec<String>,
    },
    /// The requested level is a standard one: apply it directly, as the model lists it or not.
    Apply {
        level: String,
        request: EffortRequest,
    },
}

/// Dispatch `/effort [level]`: `levels` are the session's available
/// thinking levels (empty when the model cannot think, which lists `off`
/// only), `current` is the session's active level.
pub(crate) fn effort_command(
    levels: &[String],
    current: Option<&str>,
    arg: &str,
) -> EffortCommandOutcome {
    let off = ["off".to_string()];
    let levels = if levels.is_empty() { &off[..] } else { levels };
    let requested = arg.trim().to_lowercase();
    if requested.is_empty() {
        return EffortCommandOutcome::Open(ChoicePicker::effort(levels, current));
    }
    if levels.iter().any(|level| level == &requested) {
        return EffortCommandOutcome::Apply {
            level: requested,
            request: EffortRequest::Listed,
        };
    }
    if standard_levels().any(|level| level == requested) {
        return EffortCommandOutcome::Apply {
            level: requested,
            request: EffortRequest::Unlisted,
        };
    }
    EffortCommandOutcome::Unknown {
        requested,
        levels: standard_levels().map(str::to_string).collect(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn levels() -> Vec<String> {
        ["off", "low", "medium", "high"]
            .iter()
            .map(ToString::to_string)
            .collect()
    }

    /// A model without thinking lists `off` only: the picker still opens, offering every
    /// other standard level unlisted.
    #[test]
    fn an_empty_level_list_opens_off_and_the_unlisted_levels() {
        let EffortCommandOutcome::Open(picker) = effort_command(&[], Some("off"), "") else {
            panic!("expected the picker to open")
        };
        assert_eq!(
            [
                picker.checked("off"),
                picker.checked("unlisted:minimal"),
                picker.checked("unlisted:max"),
            ],
            [Some(true), Some(false), Some(false)]
        );
    }

    #[test]
    fn a_missing_argument_opens_the_picker() {
        let outcome = effort_command(&levels(), Some("medium"), "");
        let EffortCommandOutcome::Open(picker) = outcome else {
            panic!("expected the picker to open, got {outcome:?}")
        };
        assert_eq!(picker.checked("medium"), Some(true));
        assert_eq!(picker.checked("low"), Some(false));
    }

    /// Effort is one choice, so its rows carry radio marks (the question prompt's single
    /// choice), not the resource modal's checkboxes.
    #[test]
    fn the_effort_rows_carry_radio_marks() {
        let picker = ChoicePicker::effort(&levels(), Some("medium"));
        let theme = crate::theme::Theme::builtin("prime", crate::theme::ColorMode::TrueColor);
        let rows: Vec<String> = picker
            .render(&theme, 60, &crate::keybindings::KeybindingsManager::new())
            .iter()
            .map(|line| line.iter().map(|span| span.content.as_str()).collect())
            .filter_map(|row: String| {
                let level = levels()
                    .into_iter()
                    .find(|level| row.trim_end().ends_with(level_description(level)))?;
                Some(
                    row[..row.find(level_description(&level))?]
                        .trim_end()
                        .to_string(),
                )
            })
            .collect();
        assert_eq!(
            rows,
            vec![
                "  ( ) off".to_string(),
                "  ( ) low".to_string(),
                "\u{203a} (\u{2022}) medium".to_string(),
                "  ( ) high".to_string(),
            ]
        );
    }

    #[test]
    fn a_known_argument_applies_directly() {
        match effort_command(&levels(), None, " HIGH ") {
            EffortCommandOutcome::Apply { level, request } => {
                assert_eq!((level.as_str(), request), ("high", EffortRequest::Listed));
            }
            outcome => panic!("expected apply, got {outcome:?}"),
        }
    }

    /// A standard level the model does not list applies as asked; anything else is unknown,
    /// answered with the standard levels.
    #[test]
    fn an_unlisted_standard_level_applies_and_an_unknown_one_lists_the_standard_levels() {
        let outcomes = [
            effort_command(&levels(), None, "max"),
            effort_command(&levels(), None, "sideways"),
        ];
        let described: Vec<String> = outcomes
            .iter()
            .map(|outcome| match outcome {
                EffortCommandOutcome::Apply { level, request } => format!("{level} {request:?}"),
                EffortCommandOutcome::Unknown { requested, levels } => {
                    format!("unknown {requested}: {}", levels.join(","))
                }
                EffortCommandOutcome::Open(_) => "open".to_string(),
            })
            .collect();
        assert_eq!(
            described,
            [
                "max Unlisted".to_string(),
                "unknown sideways: off,minimal,low,medium,high,xhigh,max".to_string(),
            ]
        );
    }
}
