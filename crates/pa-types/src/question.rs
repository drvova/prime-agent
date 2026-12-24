//! The kernel `ask(...)` question's wire vocabulary: the open question a surface renders (the
//! `question_open` session event and the attach snapshot's `state.pendingQuestion`), the reply a
//! surface sends back (`answer_question`), and the settled outcome (`question_closed`). The broker
//! that pairs them lives in pa-core.
//!
//! One open question is a form: its first question's fields sit at the top level (so a
//! one-question ask keeps the shape it always had), further questions ride `more`, and a
//! `context` text shows above them all.

use serde::{Deserialize, Deserializer, Serialize, Serializer};

/// The session event an open question rides.
pub const QUESTION_OPEN_EVENT: &str = "question_open";

/// The session event a settled question rides.
pub const QUESTION_CLOSED_EVENT: &str = "question_closed";

/// The client capability an attach declares when it can render and answer questions. A session
/// with no attached client declaring it has no user to ask.
pub const QUESTIONS_CAPABILITY: &str = "user_questions";

/// The answer a yes/no question's yes is.
pub const YES: &str = "yes";
/// The answer a yes/no question's no is.
pub const NO: &str = "no";
/// A deck card the user skipped.
pub const SKIP: &str = "skip";

/// What kind of answer the question takes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum QuestionKind {
    /// A free-text answer.
    Text,
    /// Exactly one of `choices`.
    Single,
    /// Any subset of `choices`.
    Multi,
    /// Yes or no: the answer is [`YES`] or [`NO`].
    YesNo,
    /// A deck of yes/no cards: one answer per card, [`YES`], [`NO`] or [`SKIP`].
    Deck,
}

/// One option of a choice question: the value its answer carries, the label the user sees
/// (the value when absent), and a line describing it. On the wire a plain string when it has
/// neither label nor description.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Choice {
    pub value: String,
    pub label: Option<String>,
    pub description: Option<String>,
}

impl Choice {
    /// A choice that is its value alone.
    #[must_use]
    pub fn plain(value: impl Into<String>) -> Self {
        Self {
            value: value.into(),
            label: None,
            description: None,
        }
    }

    /// What the user reads for it.
    #[must_use]
    pub fn label(&self) -> &str {
        self.label.as_deref().unwrap_or(&self.value)
    }
}

#[derive(Serialize, Deserialize)]
struct ChoiceObject {
    value: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    description: Option<String>,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum ChoiceWire {
    Plain(String),
    Object(ChoiceObject),
}

impl Serialize for Choice {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match (&self.label, &self.description) {
            (None, None) => serializer.serialize_str(&self.value),
            (Some(_), _) | (None, Some(_)) => ChoiceObject {
                value: self.value.clone(),
                label: self.label.clone(),
                description: self.description.clone(),
            }
            .serialize(serializer),
        }
    }
}

impl<'de> Deserialize<'de> for Choice {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        Ok(match ChoiceWire::deserialize(deserializer)? {
            ChoiceWire::Plain(value) => Choice::plain(value),
            ChoiceWire::Object(ChoiceObject {
                value,
                label,
                description,
            }) => Choice {
                value,
                label,
                description,
            },
        })
    }
}

/// One question of an open form.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QuestionItem {
    /// The name its answer is keyed by in a form of several questions (`"db"`); absent for a
    /// one-question ask.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key: Option<String>,
    pub text: String,
    pub kind: QuestionKind,
    /// The options for `single` and `multi`; empty otherwise.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub choices: Vec<Choice>,
    /// The preselected answer (the recommendation): the prefilled text, the preselected choice
    /// or choices, `yes` or `no`. Submitted on a timeout and reported when no user can answer.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub default: Vec<String>,
    /// A choice question also takes a typed answer (the surface's `Other…` row): one string
    /// that is not a choice (with the chosen ones, for `multi`).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub allow_other: bool,
    /// A deck's cards, each a yes/no call.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub cards: Vec<String>,
}

impl QuestionItem {
    /// Whether `value` is one of the choices' values.
    #[must_use]
    pub fn has_choice(&self, value: &str) -> bool {
        self.choices.iter().any(|choice| choice.value == value)
    }
}

/// One open question: a form of one or more questions.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Question {
    pub id: String,
    /// The first (often the only) question.
    #[serde(flatten)]
    pub first: QuestionItem,
    /// The form's further questions, in order.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub more: Vec<QuestionItem>,
    /// Markdown shown above the questions: findings, a diff, a table.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context: Option<String>,
    /// Seconds before the current values (else the defaults) are submitted; `None` waits for
    /// the user.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout_seconds: Option<u64>,
    /// When the timeout settles the question (epoch milliseconds, stamped by the host as it
    /// opens and again each time the user's draft resets the countdown), so every surface
    /// counts down to the same moment.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at_ms: Option<u64>,
}

impl Question {
    /// Every question of the form, in order.
    pub fn items(&self) -> impl Iterator<Item = &QuestionItem> {
        std::iter::once(&self.first).chain(&self.more)
    }

    /// The form's question count (at least one).
    #[must_use]
    pub fn item_count(&self) -> usize {
        1 + self.more.len()
    }

    /// The question at `index`.
    #[must_use]
    pub fn item(&self, index: usize) -> Option<&QuestionItem> {
        match index {
            0 => Some(&self.first),
            _ => self.more.get(index - 1),
        }
    }
}

/// A note the user attached to one option: text, images, or both.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChoiceNote {
    /// The question's index in the form.
    pub item: usize,
    /// The option's value.
    pub choice: String,
    /// The note's text (empty when the note is only images).
    pub note: String,
    /// The images the user attached to the note, in order.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub images: Vec<NoteImage>,
    /// The note's images a draft names by the handles the surface attached them under
    /// ([`QuestionReply::AttachNoteImage`]), never by their bytes: the host resolves them when a
    /// timeout submits the draft, after `images`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub image_handles: Vec<String>,
}

/// One image a note carries: base64 data and its sniffed type, as the composer sends its images.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NoteImage {
    pub mime_type: String,
    pub data: String,
}

impl NoteImage {
    /// The image's raw size: its base64 text decoded, without decoding it.
    #[must_use]
    pub fn byte_len(&self) -> u64 {
        let padding = self
            .data
            .bytes()
            .rev()
            .take_while(|byte| *byte == b'=')
            .count();
        ((self.data.len() / 4 * 3).saturating_sub(padding)) as u64
    }
}

/// The largest image a user attaches, in raw bytes, to the composer or to a note: a larger one
/// is refused with [`image_too_large`]'s words.
pub const MAX_ATTACHED_IMAGE_BYTES: u64 = 20 * 1024 * 1024;

/// `bytes` as a person reads an image's size: whole kilobytes (rounded up) under a megabyte,
/// megabytes with one decimal above (`312 KB`, `20.0 MB`).
#[must_use]
pub fn image_size_text(bytes: u64) -> String {
    if bytes < 1024 * 1024 {
        return format!("{} KB", bytes.div_ceil(1024));
    }
    let tenths = bytes * 10 / (1024 * 1024);
    format!("{}.{} MB", tenths / 10, tenths % 10)
}

/// The refusal of an image of `bytes` past [`MAX_ATTACHED_IMAGE_BYTES`].
#[must_use]
pub fn image_too_large(bytes: u64) -> String {
    format!(
        "Image too large: {} (limit {}).",
        image_size_text(bytes),
        image_size_text(MAX_ATTACHED_IMAGE_BYTES)
    )
}

/// The values a form holds: the first question's answer, the further questions' answers in
/// order (an empty answer is none), and the notes on options.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct FormValues {
    pub answer: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub more: Vec<Vec<String>>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub notes: Vec<ChoiceNote>,
}

impl FormValues {
    /// The answer to the question at `index` (empty when none).
    #[must_use]
    pub fn at(&self, index: usize) -> &[String] {
        match index {
            0 => &self.answer,
            _ => self.more.get(index - 1).map_or(&[], Vec::as_slice),
        }
    }
}

/// A surface's reply to an open question.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum QuestionReply {
    /// The user's answers.
    Answered {
        #[serde(flatten)]
        values: FormValues,
    },
    /// The user dismissed the question (Esc).
    Declined,
    /// The user started a message of their own while the form was open: the answers given so
    /// far.
    Interrupted {
        #[serde(flatten)]
        values: FormValues,
    },
    /// The form's current values, sent as the user changes them: the question stays open, its
    /// countdown starts over, and a timeout submits them.
    Draft {
        #[serde(flatten)]
        values: FormValues,
    },
    /// An image the user attached to a note of a timed form, sent once as it is attached: the
    /// host holds it under `handle` (the surface's name for it, one per image of the form) until
    /// the form settles, and the drafts name it by that handle. The question stays open.
    AttachNoteImage { handle: String, image: NoteImage },
    /// The user dropped the image held under `handle` from its note: the host lets it go.
    ReleaseNoteImage { handle: String },
}

/// How a question settled.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum QuestionStatus {
    Answered,
    Declined,
    /// The timeout elapsed; the current values (else the defaults) are the answer.
    TimedOut,
    /// Nobody can answer: no attached interactive client (print, RPC, a detached daemon session,
    /// a subagent nobody watches).
    NoUser,
    /// The asking cell was interrupted, or the session closed.
    Cancelled,
    /// The user started a message of their own; the answers given so far are the answer.
    Interrupted,
}

impl QuestionStatus {
    /// The wire slug (`"answered"`, `"timed_out"`, ...).
    #[must_use]
    pub fn slug(self) -> &'static str {
        match self {
            QuestionStatus::Answered => "answered",
            QuestionStatus::Declined => "declined",
            QuestionStatus::TimedOut => "timed_out",
            QuestionStatus::NoUser => "no_user",
            QuestionStatus::Cancelled => "cancelled",
            QuestionStatus::Interrupted => "interrupted",
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn replies_are_status_tagged() {
        let answered = QuestionReply::Answered {
            values: FormValues {
                answer: vec!["b".to_string()],
                ..FormValues::default()
            },
        };
        assert_eq!(
            serde_json::to_value(&answered).unwrap(),
            serde_json::json!({"status": "answered", "answer": ["b"]})
        );
        assert_eq!(
            serde_json::from_value::<QuestionReply>(
                serde_json::json!({"status": "answered", "answer": ["b"]})
            )
            .unwrap(),
            answered
        );
        assert_eq!(
            serde_json::from_value::<QuestionReply>(serde_json::json!({"status": "declined"}))
                .unwrap(),
            QuestionReply::Declined
        );
    }

    /// A one-question ask keeps its flat wire shape; a form's further questions ride `more`,
    /// and a choice with a label or description is an object where a plain one is a string.
    #[test]
    fn a_form_keeps_the_one_question_shape_and_adds_its_questions() {
        let question = Question {
            id: "q1".to_string(),
            first: QuestionItem {
                key: Some("db".to_string()),
                text: "Which database?".to_string(),
                kind: QuestionKind::Single,
                choices: vec![
                    Choice {
                        value: "pg".to_string(),
                        label: Some("Postgres".to_string()),
                        description: Some("already in compose".to_string()),
                    },
                    Choice::plain("sqlite"),
                ],
                default: vec!["pg".to_string()],
                allow_other: true,
                cards: Vec::new(),
            },
            more: vec![QuestionItem {
                key: Some("tests".to_string()),
                text: "Run the slow suite?".to_string(),
                kind: QuestionKind::YesNo,
                choices: Vec::new(),
                default: Vec::new(),
                allow_other: false,
                cards: Vec::new(),
            }],
            context: Some("The cache needs a store.".to_string()),
            timeout_seconds: None,
            expires_at_ms: None,
        };
        let wire = serde_json::to_value(&question).unwrap();
        assert_eq!(
            wire,
            serde_json::json!({
                "id": "q1", "key": "db", "text": "Which database?", "kind": "single",
                "choices": [
                    {"value": "pg", "label": "Postgres", "description": "already in compose"},
                    "sqlite",
                ],
                "default": ["pg"], "allowOther": true,
                "more": [{"key": "tests", "text": "Run the slow suite?", "kind": "yes_no"}],
                "context": "The cache needs a store.",
            })
        );
        assert_eq!(serde_json::from_value::<Question>(wire).unwrap(), question);
    }
}
