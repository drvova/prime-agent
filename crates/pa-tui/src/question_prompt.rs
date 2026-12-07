//! The inline answer panel for a kernel `ask(...)` question (`question_open`): it replaces the
//! composer while the question waits, rendered in the shared menu grammar. A form walks its
//! questions one at a time: the context (markdown) on top, the questions already answered folded
//! to `✓ question → answer`, the current one as the title with its rows, a `N more questions`
//! line, the live timeout countdown and the key footer.
//!
//! Rows by kind: numbered choices (`( )`/`(•)` for one, `[ ]`/`[x]` for several) with their
//! descriptions trailing and an `Other…` row when the question takes a typed answer
//! (`allowOther`); `Yes`/`No` for a yes/no question; one card at a time for a deck, with its
//! tally; a bordered text field for a free-text question.
//!
//! Keys (every one resolves through the keybinding registry, except the literal digit row, `n`
//! and the deck's arrows): Up/Down move; a digit picks its row (one choice: answers at once;
//! several: toggles it); `app.question.toggle` (Space) toggles a multi-choice row; `n` writes a
//! note on the selected option (Enter keeps it, Esc drops the edit), which takes images as the
//! composer does (a pasted image or image path, `app.clipboard.pasteImage`; the session UI
//! loads them, [`QuestionPrompt::attach_note_image`]); Enter answers the question
//! and moves to the next (on `Other…` it opens the text field, where Enter answers the typed
//! text and Esc goes back to the choices), the last one sends the form; Esc goes back to the
//! previous question, and on the first declines. On a deck, Right is yes, Left no, Up skips,
//! Down undoes the last card, and Enter sends (an unanswered card is skipped). Any other
//! printable key starts a message of the user's own: the panel sends the answers given so far
//! (`interrupted`) and the composer takes the key. Ctrl+C is not the panel's: it passes through
//! to the app, which interrupts the turn (and so withdraws the question). A click on a row acts
//! like its digit, except that a click on a single-choice row selects it (Enter answers).

use std::cell::RefCell;

use pa_types::question::{
    ChoiceNote, FormValues, NoteImage, Question, QuestionItem, QuestionKind, QuestionReply, NO,
    SKIP, YES,
};

use crate::keybindings::KeybindingsManager;
use crate::menu_chrome::{Footer, HintRank, CHROME_INDENT};
use crate::menu_panel::MenuSegment;
use crate::search_input::SearchInput;
use crate::theme::{Theme, ThemeColor};
use crate::width::{truncate_line, wrap_text};
use crate::{Line, Span};

/// The `Other…` row's label.
const OTHER_LABEL: &str = "Other\u{2026}";
/// The typed-answer field's placeholder.
const TYPE_PLACEHOLDER: &str = "Type your answer";
/// The note field's placeholder.
const NOTE_PLACEHOLDER: &str = "Write a note on this option";
/// The most context rows the panel shows; the rest is counted.
const CONTEXT_MAX_ROWS: usize = 12;

/// What one key did to the panel.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum QuestionAction {
    /// Send this reply for the open question.
    Reply(QuestionReply),
    /// The key moved the selection or edited an answer.
    Handled,
    /// Not the panel's key: the app handles it (Ctrl+C interrupts the turn).
    PassThrough,
    /// The user started a message of their own: send this reply (the answers given so far),
    /// then the composer takes the key.
    Interrupt(QuestionReply),
}

/// Whether the keys drive the current question's rows, its text field, or a note.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Entry {
    Choosing,
    Typing,
    Noting,
}

/// One question's answer state.
#[derive(Debug, Clone)]
struct ItemState {
    /// The selected row: a choice index, `choices.len()` for `Other…`, or 0/1 for yes/no.
    selected: usize,
    checked: Vec<bool>,
    input: SearchInput,
    /// A deck's answers so far, in card order.
    deck: Vec<&'static str>,
    /// The answer given when the user moved past the question.
    answer: Option<Vec<String>>,
}

impl ItemState {
    /// The question's recommendation preselected: the default choice selected (or checked),
    /// the default text prefilled, the default yes or no selected.
    fn new(item: &QuestionItem) -> Self {
        let checked: Vec<bool> = item
            .choices
            .iter()
            .map(|choice| item.default.contains(&choice.value))
            .collect();
        let selected = match item.kind {
            QuestionKind::YesNo => {
                usize::from(item.default.first().is_some_and(|value| value == NO))
            }
            QuestionKind::Text
            | QuestionKind::Single
            | QuestionKind::Multi
            | QuestionKind::Deck => checked.iter().position(|checked| *checked).unwrap_or(0),
        };
        let mut input = SearchInput::new();
        if item.kind == QuestionKind::Text {
            if let Some(default) = item.default.first() {
                input.prefill(default);
            }
        }
        Self {
            selected,
            checked,
            input,
            deck: Vec::new(),
            answer: None,
        }
    }
}

/// One open question's answer state.
#[derive(Debug, Clone)]
pub(crate) struct QuestionPrompt {
    pub(crate) question: Question,
    /// The question being answered.
    current: usize,
    items: Vec<ItemState>,
    entry: Entry,
    note: SearchInput,
    /// The images of the note being written, each with the handle the host holds it under.
    note_images: Vec<(String, NoteImage)>,
    /// The note images attached so far: the next one's handle is `note-image-<count + 1>`.
    attached_note_images: u64,
    /// A timed question's image replies not sent yet: each image as it is attached, each
    /// release (drafts name the images by handle, [`Self::draft`]).
    image_replies: Vec<QuestionReply>,
    notes: Vec<ChoiceNote>,
    /// The context's rendered rows and the width they were rendered at.
    context_rows: RefCell<Option<(usize, Vec<Line>)>>,
}

impl QuestionPrompt {
    /// Open the panel on the first question, every question's recommendation preselected.
    #[must_use]
    pub(crate) fn new(question: Question) -> Self {
        let items = question.items().map(ItemState::new).collect();
        let entry = entry_for(&question.first);
        Self {
            question,
            current: 0,
            items,
            entry,
            note: SearchInput::new(),
            note_images: Vec::new(),
            attached_note_images: 0,
            image_replies: Vec::new(),
            notes: Vec::new(),
            context_rows: RefCell::new(None),
        }
    }

    /// The host moved the deadline (a draft started the countdown over): follow it, keeping
    /// the answers.
    pub(crate) fn follow_deadline(&mut self, expires_at_ms: Option<u64>) {
        self.question.expires_at_ms = expires_at_ms;
    }

    fn item(&self) -> &QuestionItem {
        self.question
            .item(self.current)
            .unwrap_or(&self.question.first)
    }

    fn state(&self) -> &ItemState {
        &self.items[self.current]
    }

    fn state_mut(&mut self) -> &mut ItemState {
        &mut self.items[self.current]
    }

    /// The current question's selectable rows: the choices plus `Other…`, or yes and no.
    fn row_count(&self) -> usize {
        let item = self.item();
        match item.kind {
            QuestionKind::Single | QuestionKind::Multi => {
                item.choices.len() + usize::from(item.allow_other)
            }
            QuestionKind::YesNo => 2,
            QuestionKind::Text | QuestionKind::Deck => 0,
        }
    }

    /// Whether the note editor is open: it takes images as the composer does.
    pub(crate) fn noting(&self) -> bool {
        self.entry == Entry::Noting
    }

    /// Attach `image` to the note being written; its number in the note (`[image #N]`). A timed
    /// question hands it to the host now, under a handle of its own ([`Self::take_image_replies`]).
    pub(crate) fn attach_note_image(&mut self, image: NoteImage) -> u64 {
        self.attached_note_images += 1;
        let handle = format!("note-image-{}", self.attached_note_images);
        if self.times_out() {
            self.image_replies.push(QuestionReply::AttachNoteImage {
                handle: handle.clone(),
                image: image.clone(),
            });
        }
        self.note_images.push((handle, image));
        u64::try_from(self.note_images.len()).unwrap_or(u64::MAX)
    }

    /// The image replies to send before the next draft, in order.
    pub(crate) fn take_image_replies(&mut self) -> Vec<QuestionReply> {
        std::mem::take(&mut self.image_replies)
    }

    /// One bracketed paste: the open text field takes it.
    pub(crate) fn paste(&mut self, text: &str) {
        match self.entry {
            Entry::Typing => self.state_mut().input.paste(text),
            Entry::Noting => self.note.paste(text),
            Entry::Choosing => {}
        }
    }

    /// One key id.
    pub(crate) fn handle_key(&mut self, key: &str, kb: &KeybindingsManager) -> QuestionAction {
        if kb.matches(key, "app.clear") || kb.matches(key, "app.interrupt") {
            return QuestionAction::PassThrough;
        }
        match self.entry {
            Entry::Typing => self.typing_key(key, kb),
            Entry::Noting => self.noting_key(key, kb),
            Entry::Choosing if self.item().kind == QuestionKind::Deck => self.deck_key(key, kb),
            Entry::Choosing => self.choosing_key(key, kb),
        }
    }

    fn typing_key(&mut self, key: &str, kb: &KeybindingsManager) -> QuestionAction {
        let kind = self.item().kind;
        if kb.matches(key, "tui.select.cancel") {
            if kind == QuestionKind::Text {
                return self.back();
            }
            // Back to the choices; the typed text stays for a second try.
            self.entry = Entry::Choosing;
            return QuestionAction::Handled;
        }
        if kb.matches(key, "tui.select.confirm") {
            let text = self.state().input.value().trim().to_string();
            if text.is_empty() {
                return QuestionAction::Handled;
            }
            let mut answer = match kind {
                QuestionKind::Multi => self.checked_choices(),
                QuestionKind::Text
                | QuestionKind::Single
                | QuestionKind::YesNo
                | QuestionKind::Deck => Vec::new(),
            };
            answer.push(text);
            return self.advance(answer);
        }
        self.state_mut().input.handle_key(key, kb);
        QuestionAction::Handled
    }

    fn noting_key(&mut self, key: &str, kb: &KeybindingsManager) -> QuestionAction {
        if kb.matches(key, "tui.select.cancel") {
            // The images this edit attached leave with it; the kept note keeps its own.
            let kept: Vec<String> = self
                .note_on_selected()
                .map_or_default(|note| note.image_handles.clone());
            for (handle, _) in std::mem::take(&mut self.note_images) {
                if self.times_out() && !kept.contains(&handle) {
                    self.image_replies
                        .push(QuestionReply::ReleaseNoteImage { handle });
                }
            }
            self.entry = Entry::Choosing;
            return QuestionAction::Handled;
        }
        if kb.matches(key, "tui.select.confirm") {
            let Some(choice) = self.selected_choice() else {
                self.entry = Entry::Choosing;
                return QuestionAction::Handled;
            };
            let item = self.current;
            self.notes
                .retain(|note| !(note.item == item && note.choice == choice));
            let text = self.note.value().trim().to_string();
            let (image_handles, images): (Vec<String>, Vec<NoteImage>) =
                std::mem::take(&mut self.note_images).into_iter().unzip();
            if !text.is_empty() || !images.is_empty() {
                self.notes.push(ChoiceNote {
                    item,
                    choice,
                    note: text,
                    images,
                    image_handles,
                });
            }
            self.entry = Entry::Choosing;
            return QuestionAction::Handled;
        }
        self.note.handle_key(key, kb);
        QuestionAction::Handled
    }

    fn choosing_key(&mut self, key: &str, kb: &KeybindingsManager) -> QuestionAction {
        if kb.matches(key, "tui.select.cancel") {
            return self.back();
        }
        let count = self.row_count().max(1);
        if kb.matches(key, "tui.select.confirm") {
            return self.confirm();
        }
        if kb.matches(key, "tui.select.up") {
            let state = self.state_mut();
            state.selected = (state.selected + count - 1) % count;
        } else if kb.matches(key, "tui.select.down") {
            let state = self.state_mut();
            state.selected = (state.selected + 1) % count;
        } else if self.item().kind == QuestionKind::Multi && kb.matches(key, "app.question.toggle")
        {
            return self.pick(self.state().selected, Pick::Toggle);
        } else if let Some(row) = digit_row(key).filter(|row| *row < count) {
            return self.pick(row, Pick::Commit);
        } else if self.item().kind == QuestionKind::YesNo && (key == "y" || key == "n") {
            return self.pick(usize::from(key == "n"), Pick::Commit);
        } else if key == "n" && self.selected_choice().is_some() {
            let existing = self.note_on_selected().cloned();
            self.note
                .prefill(existing.as_ref().map_or("", |note| note.note.as_str()));
            self.note_images = existing
                .map_or_default(|note| note.image_handles.into_iter().zip(note.images).collect());
            self.entry = Entry::Noting;
        } else if let Some(action) = self.unclaimed(key) {
            return action;
        }
        QuestionAction::Handled
    }

    /// A deck: Right is yes, Left no, Up skips the card, Down undoes the last one, Enter sends.
    fn deck_key(&mut self, key: &str, kb: &KeybindingsManager) -> QuestionAction {
        if kb.matches(key, "tui.select.cancel") {
            return self.back();
        }
        if kb.matches(key, "tui.select.confirm") {
            let cards = self.item().cards.len();
            let mut answer: Vec<String> = self
                .state()
                .deck
                .iter()
                .map(|card| (*card).to_string())
                .collect();
            answer.resize(cards, SKIP.to_string());
            return self.advance(answer);
        }
        let cards = self.item().cards.len();
        let call = match key {
            "right" => Some(YES),
            "left" => Some(NO),
            "up" => Some(SKIP),
            "down" => {
                self.state_mut().deck.pop();
                return QuestionAction::Handled;
            }
            _ => None,
        };
        match call {
            Some(call) => {
                let deck = &mut self.state_mut().deck;
                if deck.len() < cards {
                    deck.push(call);
                }
                QuestionAction::Handled
            }
            None => self.unclaimed(key).unwrap_or(QuestionAction::Handled),
        }
    }

    /// A key no row claims: a chord stays the app's (Ctrl+O, the viewport keys, the todo tray
    /// toggle); a printable key starts the user's own message, ending the form with the answers
    /// given so far; any other key stops here so nothing reaches the hidden composer.
    fn unclaimed(&self, key: &str) -> Option<QuestionAction> {
        if key.starts_with("ctrl+") || key.starts_with("alt+") {
            return Some(QuestionAction::PassThrough);
        }
        let mut letters = key.chars();
        // A digit past the rows stays the panel's.
        let printable = matches!(
            (letters.next(), letters.next()),
            (Some(letter), None) if !letter.is_control() && !letter.is_ascii_digit()
        );
        printable.then(|| {
            QuestionAction::Interrupt(QuestionReply::Interrupted {
                values: self.given_values(),
            })
        })
    }

    /// A click on item row `row` (the click surface's index): a digit's pick, except that a
    /// single-choice row only takes the selection.
    pub(crate) fn click_row(&mut self, row: usize) -> QuestionAction {
        if self.entry != Entry::Choosing || row >= self.row_count() {
            return QuestionAction::Handled;
        }
        self.pick(row, Pick::Toggle)
    }

    /// Select `row` and act on it: `Other…` opens the text field; a multi-choice row toggles;
    /// a single-choice or yes/no row answers on [`Pick::Commit`] (a digit) and is only
    /// selected on [`Pick::Toggle`] (Space, a click).
    fn pick(&mut self, row: usize, pick: Pick) -> QuestionAction {
        let kind = self.item().kind;
        let choices = self.item().choices.len();
        self.state_mut().selected = row;
        if row == choices && matches!(kind, QuestionKind::Single | QuestionKind::Multi) {
            self.entry = Entry::Typing;
            return QuestionAction::Handled;
        }
        match (kind, pick) {
            (QuestionKind::Multi, Pick::Commit | Pick::Toggle) => {
                if let Some(checked) = self.state_mut().checked.get_mut(row) {
                    *checked = !*checked;
                }
                QuestionAction::Handled
            }
            (QuestionKind::Single | QuestionKind::YesNo, Pick::Commit) => self.confirm(),
            (
                QuestionKind::Single
                | QuestionKind::YesNo
                | QuestionKind::Text
                | QuestionKind::Deck,
                Pick::Toggle,
            )
            | (QuestionKind::Text | QuestionKind::Deck, Pick::Commit) => QuestionAction::Handled,
        }
    }

    /// Enter on the rows: `Other…` opens the text field; otherwise the answer is the selected
    /// choice (one), every checked choice (several), or yes or no.
    fn confirm(&mut self) -> QuestionAction {
        let item = self.item();
        let selected = self.state().selected;
        let answer = match item.kind {
            QuestionKind::Single | QuestionKind::Multi if selected == item.choices.len() => {
                self.entry = Entry::Typing;
                return QuestionAction::Handled;
            }
            QuestionKind::Multi => self.checked_choices(),
            QuestionKind::YesNo => vec![if selected == 0 { YES } else { NO }.to_string()],
            QuestionKind::Single | QuestionKind::Text | QuestionKind::Deck => item
                .choices
                .get(selected)
                .map(|choice| choice.value.clone())
                .into_iter()
                .collect(),
        };
        self.advance(answer)
    }

    /// Record the current question's answer and move to the next one; past the last, send the
    /// form.
    fn advance(&mut self, answer: Vec<String>) -> QuestionAction {
        self.state_mut().answer = Some(answer);
        if self.current + 1 < self.question.item_count() {
            self.current += 1;
            self.entry = entry_for(self.item());
            return QuestionAction::Handled;
        }
        QuestionAction::Reply(QuestionReply::Answered {
            values: self.given_values(),
        })
    }

    /// Esc on a question: back to the previous one, or on the first, decline.
    fn back(&mut self) -> QuestionAction {
        if self.current == 0 {
            return QuestionAction::Reply(QuestionReply::Declined);
        }
        self.current -= 1;
        self.entry = entry_for(self.item());
        QuestionAction::Handled
    }

    fn checked_choices(&self) -> Vec<String> {
        self.item()
            .choices
            .iter()
            .zip(&self.state().checked)
            .filter(|(_, checked)| **checked)
            .map(|(choice, _)| choice.value.clone())
            .collect()
    }

    /// The selected row's choice value, when it is a choice.
    fn selected_choice(&self) -> Option<String> {
        match self.item().kind {
            QuestionKind::Single | QuestionKind::Multi => self
                .item()
                .choices
                .get(self.state().selected)
                .map(|choice| choice.value.clone()),
            QuestionKind::Text | QuestionKind::YesNo | QuestionKind::Deck => None,
        }
    }

    fn note_on(&self, item: usize, choice: &str) -> Option<&ChoiceNote> {
        self.notes
            .iter()
            .find(|note| note.item == item && note.choice == choice)
    }

    fn note_on_selected(&self) -> Option<&ChoiceNote> {
        let choice = self.selected_choice()?;
        self.note_on(self.current, &choice)
    }

    /// The answers the user gave (each question they moved past) and their notes, which carry
    /// their images whole: an answer is sent once.
    fn given_values(&self) -> FormValues {
        let notes = self
            .notes
            .iter()
            .map(|note| ChoiceNote {
                image_handles: Vec::new(),
                ..note.clone()
            })
            .collect();
        form_values(
            self.items
                .iter()
                .map(|state| state.answer.clone().unwrap_or_default()),
            notes,
        )
    }

    /// The form's current values, for the host to submit on a timeout: the answers given, the
    /// current question as it stands, and the recommendations of those not reached yet. A
    /// draft is sent at every key, so its notes name their images by the handles the host
    /// holds them under ([`Self::take_image_replies`]), never by their bytes.
    #[must_use]
    pub(crate) fn draft(&self) -> QuestionReply {
        let current = self.current_values();
        let values = self.items.iter().enumerate().map(|(index, state)| {
            match (&state.answer, index.cmp(&self.current)) {
                (Some(answer), _) => answer.clone(),
                (None, std::cmp::Ordering::Equal) => current.clone(),
                (None, std::cmp::Ordering::Less | std::cmp::Ordering::Greater) => self
                    .question
                    .item(index)
                    .map_or_default(|item| item.default.clone()),
            }
        });
        let notes = self
            .notes
            .iter()
            .map(|note| ChoiceNote {
                images: Vec::new(),
                ..note.clone()
            })
            .collect();
        QuestionReply::Draft {
            values: form_values(values, notes),
        }
    }

    /// The current question's answer as its rows stand.
    fn current_values(&self) -> Vec<String> {
        let item = self.item();
        let state = self.state();
        match item.kind {
            QuestionKind::Text => {
                let text = state.input.value().trim();
                if text.is_empty() {
                    Vec::new()
                } else {
                    vec![text.to_string()]
                }
            }
            QuestionKind::Single => item
                .choices
                .get(state.selected)
                .map(|choice| choice.value.clone())
                .into_iter()
                .collect(),
            QuestionKind::Multi => self.checked_choices(),
            QuestionKind::YesNo => vec![if state.selected == 0 { YES } else { NO }.to_string()],
            QuestionKind::Deck => {
                let mut answer: Vec<String> =
                    state.deck.iter().map(|card| (*card).to_string()).collect();
                answer.resize(item.cards.len(), SKIP.to_string());
                answer
            }
        }
    }

    /// Whether the question counts down to a deadline (the keys then send drafts).
    #[must_use]
    pub(crate) fn times_out(&self) -> bool {
        self.question.timeout_seconds.is_some()
    }
}

/// Where the keys start on `item`: a free-text question's field, else its rows.
fn entry_for(item: &QuestionItem) -> Entry {
    match item.kind {
        QuestionKind::Text => Entry::Typing,
        QuestionKind::Single | QuestionKind::Multi | QuestionKind::YesNo | QuestionKind::Deck => {
            Entry::Choosing
        }
    }
}

/// A form's values from each question's answer in order, and the notes.
fn form_values(answers: impl Iterator<Item = Vec<String>>, notes: Vec<ChoiceNote>) -> FormValues {
    let mut answers = answers;
    FormValues {
        answer: answers.next().unwrap_or_default(),
        more: answers.collect(),
        notes,
    }
}

/// How a row pick acts on a single-choice row.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Pick {
    /// A digit: answer with the row.
    Commit,
    /// Space or a click: take the selection only.
    Toggle,
}

fn text_width(width: usize) -> usize {
    width.saturating_sub(CHROME_INDENT.len() + 2).max(1)
}

/// The item row a digit key picks: `1` is the first row, up to `9`.
fn digit_row(key: &str) -> Option<usize> {
    match key.as_bytes() {
        [digit @ b'1'..=b'9'] => Some(usize::from(digit - b'1')),
        _ => None,
    }
}

/// An answer as the user reads it: the choices' labels, yes or no, a deck's tally.
fn answer_label(item: &QuestionItem, answer: &[String]) -> String {
    match item.kind {
        QuestionKind::Deck => deck_tally(answer.iter().map(String::as_str)),
        QuestionKind::YesNo => answer
            .first()
            .map_or("", |value| if value == YES { "Yes" } else { "No" })
            .to_string(),
        QuestionKind::Text | QuestionKind::Single | QuestionKind::Multi => answer
            .iter()
            .map(|value| {
                item.choices
                    .iter()
                    .find(|choice| &choice.value == value)
                    .map_or(value.as_str(), |choice| choice.label())
            })
            .collect::<Vec<_>>()
            .join(", "),
    }
}

/// A deck's tally: `2 yes · 1 no · 1 skipped`.
fn deck_tally<'a>(calls: impl Iterator<Item = &'a str>) -> String {
    let (mut yes, mut no, mut skipped) = (0, 0, 0);
    for call in calls {
        match call {
            YES => yes += 1,
            NO => no += 1,
            _ => skipped += 1,
        }
    }
    format!("{yes} yes \u{b7} {no} no \u{b7} {skipped} skipped")
}

impl QuestionPrompt {
    /// The rows above the current question's first row in [`Self::render`] at `width`: the
    /// leading blank, the context, the answered questions, the title, and its blank (the click
    /// surface's chrome rows).
    #[must_use]
    pub(crate) fn chrome_rows(&self, theme: &Theme, width: usize) -> usize {
        self.head(theme, width).len()
    }

    /// The selectable item rows [`Self::render`] draws (none while a text field is open).
    #[must_use]
    pub(crate) fn item_rows(&self) -> usize {
        match self.entry {
            Entry::Choosing => self.row_count(),
            Entry::Typing | Entry::Noting => 0,
        }
    }

    /// The context's rows at `width`, rendered once per width.
    fn context(&self, theme: &Theme, width: usize) -> Vec<Line> {
        let Some(context) = self.question.context.as_deref() else {
            return Vec::new();
        };
        let mut cached = self.context_rows.borrow_mut();
        if cached.as_ref().is_none_or(|(at, _)| *at != width) {
            let inner = text_width(width);
            let style = crate::markdown::MarkdownStyle::from_theme(theme);
            let mut rows: Vec<Line> = crate::markdown::render_markdown(context, inner, &style)
                .into_iter()
                .map(|line| {
                    let mut row = vec![Span::raw(format!("{CHROME_INDENT}  "))];
                    row.extend(line);
                    row
                })
                .collect();
            if rows.len() > CONTEXT_MAX_ROWS {
                let hidden = rows.len() - (CONTEXT_MAX_ROWS - 1);
                rows.truncate(CONTEXT_MAX_ROWS - 1);
                rows.push(vec![
                    Span::raw(format!("{CHROME_INDENT}  ")),
                    theme.fg_span(ThemeColor::Dim, format!("\u{2026} {hidden} more lines")),
                ]);
            }
            rows.push(Vec::new());
            *cached = Some((width, rows));
        }
        cached.as_ref().map_or_default(|(_, rows)| rows.clone())
    }

    /// Everything above the current question's rows.
    fn head(&self, theme: &Theme, width: usize) -> Vec<Line> {
        let mut lines: Vec<Line> = vec![Vec::new()];
        lines.extend(self.context(theme, width));
        // The questions answered so far fold to their answers.
        for (index, item) in self.question.items().enumerate().take(self.current) {
            let answer = self.items[index].answer.as_deref().unwrap_or_default();
            lines.push(truncate_line(
                &vec![
                    Span::raw(CHROME_INDENT),
                    theme.fg_span(ThemeColor::Success, "\u{2713} "),
                    theme.fg_span(ThemeColor::Muted, item.text.clone()),
                    theme.fg_span(ThemeColor::Dim, " \u{2192} "),
                    Span::raw(answer_label(item, answer)),
                ],
                width,
                "\u{2026}",
            ));
        }
        let total = self.question.item_count();
        let title = if total > 1 {
            format!("{} ({}/{total})", self.item().text, self.current + 1)
        } else {
            self.item().text.clone()
        };
        for (index, row) in wrap_text(&title, text_width(width)).into_iter().enumerate() {
            let mut line = vec![
                Span::raw(CHROME_INDENT),
                theme.fg_span(ThemeColor::Accent, if index == 0 { "? " } else { "  " }),
            ];
            line.extend(
                row.into_iter()
                    .map(|span| theme.bold(theme.fg_span(ThemeColor::Text, span.content))),
            );
            lines.push(line);
        }
        lines.push(Vec::new());
        lines
    }

    /// The panel's rows at `width`; `now_ms` (epoch milliseconds) drives the timeout countdown.
    #[must_use]
    pub(crate) fn render(
        &self,
        theme: &Theme,
        width: usize,
        kb: &KeybindingsManager,
        now_ms: u64,
    ) -> Vec<Line> {
        let mut lines = self.head(theme, width);
        let kind = self.item().kind;
        match self.entry {
            Entry::Choosing if kind == QuestionKind::Deck => {
                self.render_deck(&mut lines, theme, width);
            }
            Entry::Choosing => self.render_rows(&mut lines, theme, width),
            Entry::Typing => {
                if kind != QuestionKind::Text {
                    self.render_rows(&mut lines, theme, width);
                    lines.push(Vec::new());
                }
                lines.extend(crate::menu_panel::search_field_lines(
                    theme,
                    width,
                    self.state().input.value(),
                    self.state().input.cursor(),
                    true,
                    TYPE_PLACEHOLDER,
                ));
            }
            Entry::Noting => {
                self.render_rows(&mut lines, theme, width);
                lines.push(Vec::new());
                lines.extend(crate::menu_panel::search_field_lines(
                    theme,
                    width,
                    self.note.value(),
                    self.note.cursor(),
                    true,
                    NOTE_PLACEHOLDER,
                ));
                // The note's images as the composer marks its own: `[image #N]`.
                if !self.note_images.is_empty() {
                    let chips = (1..=self.note_images.len())
                        .map(|number| {
                            crate::image_markers::format_image_marker(
                                u64::try_from(number).unwrap_or(u64::MAX),
                            )
                        })
                        .collect::<Vec<_>>()
                        .join(" ");
                    lines.push(vec![
                        Span::raw(CHROME_INDENT),
                        theme.fg_span(ThemeColor::Accent, chips),
                    ]);
                }
            }
        }
        let later = self.question.item_count() - self.current - 1;
        if later > 0 {
            lines.push(vec![
                Span::raw(CHROME_INDENT),
                theme.fg_span(
                    ThemeColor::Dim,
                    format!("{later} more question{}", if later == 1 { "" } else { "s" }),
                ),
            ]);
        }
        if let Some(seconds) = self.question.timeout_seconds {
            // The countdown runs from the host's deadline; an older host sends none, and the
            // whole timeout shows instead.
            let left = self.question.expires_at_ms.map_or(seconds, |expires| {
                expires.saturating_sub(now_ms).div_ceil(1000)
            });
            let text = if self.question.item_count() > 1 {
                format!("Sends the current answers in {left}s")
            } else {
                let first = &self.question.first;
                let fallback = if first.default.is_empty() {
                    "no answer".to_string()
                } else {
                    answer_label(first, &first.default)
                };
                format!("Continues with {fallback} in {left}s")
            };
            lines.push(truncate_line(
                &vec![
                    Span::raw(CHROME_INDENT),
                    theme.fg_span(ThemeColor::Dim, text),
                ],
                width,
                "\u{2026}",
            ));
        }
        lines.push(Vec::new());
        lines.extend(self.footer(kb).rows(theme, width));
        lines
    }

    fn render_rows(&self, lines: &mut Vec<Line>, theme: &Theme, width: usize) {
        let choosing = self.entry == Entry::Choosing;
        let item = self.item();
        let state = self.state();
        let labels: Vec<(String, Option<&str>)> = match item.kind {
            QuestionKind::YesNo => vec![("Yes".to_string(), None), ("No".to_string(), None)],
            QuestionKind::Text
            | QuestionKind::Single
            | QuestionKind::Multi
            | QuestionKind::Deck => item
                .choices
                .iter()
                .map(|choice| (choice.label().to_string(), choice.description.as_deref()))
                .collect(),
        };
        for (index, (label, description)) in labels.iter().enumerate() {
            // A multi-choice row shows its checkbox; a single-choice row its radio, filled at
            // the selection (Enter answers the selected row).
            let on = match item.kind {
                QuestionKind::Multi => state.checked.get(index).copied().unwrap_or(false),
                QuestionKind::Text
                | QuestionKind::Single
                | QuestionKind::YesNo
                | QuestionKind::Deck => index == state.selected,
            };
            let mark = match (item.kind, on) {
                (QuestionKind::Multi, true) => "[x]",
                (QuestionKind::Multi, false) => "[ ]",
                (
                    QuestionKind::Text
                    | QuestionKind::Single
                    | QuestionKind::YesNo
                    | QuestionKind::Deck,
                    true,
                ) => "(\u{2022})",
                (
                    QuestionKind::Text
                    | QuestionKind::Single
                    | QuestionKind::YesNo
                    | QuestionKind::Deck,
                    false,
                ) => "( )",
            };
            let primary: Line = vec![
                theme.fg_span(
                    if on {
                        ThemeColor::Success
                    } else {
                        ThemeColor::Dim
                    },
                    mark,
                ),
                theme.fg_span(ThemeColor::Dim, format!(" {}. ", index + 1)),
                Span::raw(label.clone()),
            ];
            // A noted option says so, and how many images its note carries.
            let noted = item
                .choices
                .get(index)
                .and_then(|choice| self.note_on(self.current, &choice.value))
                .map(|note| match note.images.len() {
                    0 => "\u{270e} note".to_string(),
                    images => format!(
                        "\u{270e} note \u{b7} {images} image{}",
                        if images == 1 { "" } else { "s" }
                    ),
                });
            let mut trailing: Vec<MenuSegment<'_>> = Vec::new();
            if let Some(noted) = &noted {
                trailing.push(MenuSegment::themed(ThemeColor::Accent, noted));
            }
            if let Some(description) = description {
                trailing.push(MenuSegment::muted(description));
            }
            lines.push(crate::menu_panel::menu_row(
                theme,
                width,
                primary,
                &trailing,
                choosing && index == state.selected,
            ));
        }
        if item.allow_other && matches!(item.kind, QuestionKind::Single | QuestionKind::Multi) {
            let index = item.choices.len();
            let primary: Line = vec![
                theme.fg_span(ThemeColor::Dim, "   "),
                theme.fg_span(ThemeColor::Dim, format!(" {}. ", index + 1)),
                theme.fg_span(ThemeColor::Muted, OTHER_LABEL),
            ];
            lines.push(crate::menu_panel::menu_row(
                theme,
                width,
                primary,
                &[],
                index == state.selected,
            ));
        }
    }

    /// A deck: the current card and the tally so far (every card called: Enter sends).
    fn render_deck(&self, lines: &mut Vec<Line>, theme: &Theme, width: usize) {
        let item = self.item();
        let deck = &self.state().deck;
        match item.cards.get(deck.len()) {
            Some(card) => {
                lines.push(vec![
                    Span::raw(CHROME_INDENT),
                    theme.fg_span(
                        ThemeColor::Dim,
                        format!("Card {}/{}", deck.len() + 1, item.cards.len()),
                    ),
                ]);
                for row in wrap_text(card, text_width(width)) {
                    let mut line = vec![Span::raw(format!("{CHROME_INDENT}  "))];
                    line.extend(
                        row.into_iter()
                            .map(|span| theme.bold(theme.fg_span(ThemeColor::Text, span.content))),
                    );
                    lines.push(line);
                }
            }
            None => lines.push(vec![
                Span::raw(CHROME_INDENT),
                theme.fg_span(ThemeColor::Success, "Every card is called"),
            ]),
        }
        lines.push(vec![
            Span::raw(CHROME_INDENT),
            theme.fg_span(ThemeColor::Dim, deck_tally(deck.iter().copied())),
        ]);
    }

    fn footer(&self, kb: &KeybindingsManager) -> Footer {
        let digits = self.row_count().min(9);
        let back = if self.current == 0 { "decline" } else { "back" };
        let enter = if self.current + 1 == self.question.item_count() {
            "answer"
        } else {
            "next"
        };
        let kind = self.item().kind;
        match self.entry {
            Entry::Noting => Footer::new()
                .bound(kb, &["tui.select.confirm"], "keep note", HintRank::Core)
                .bound(kb, &["tui.select.cancel"], "cancel", HintRank::Core)
                .bound(
                    kb,
                    &["app.clipboard.pasteImage"],
                    "paste image",
                    HintRank::Useful,
                ),
            Entry::Typing => Footer::new()
                .bound(kb, &["tui.select.confirm"], enter, HintRank::Core)
                .bound(
                    kb,
                    &["tui.select.cancel"],
                    if kind == QuestionKind::Text {
                        back
                    } else {
                        "back"
                    },
                    HintRank::Core,
                ),
            Entry::Choosing => {
                let footer =
                    match kind {
                        QuestionKind::Deck => Footer::new()
                            .keys(["\u{2192}".to_string()], "yes", HintRank::Core)
                            .keys(["\u{2190}".to_string()], "no", HintRank::Core)
                            .keys(["\u{2191}".to_string()], "skip", HintRank::Useful)
                            .keys(["\u{2193}".to_string()], "undo", HintRank::Useful),
                        QuestionKind::Multi => Footer::new()
                            .navigate(kb)
                            .keys(
                                kb.get_keys("app.question.toggle")
                                    .into_iter()
                                    .chain([format!("1-{digits}")]),
                                "toggle",
                                HintRank::Useful,
                            )
                            .keys(["n".to_string()], "note", HintRank::Extra),
                        QuestionKind::Single => Footer::new()
                            .navigate(kb)
                            .keys([format!("1-{digits}")], "pick", HintRank::Extra)
                            .keys(["n".to_string()], "note", HintRank::Extra),
                        QuestionKind::Text | QuestionKind::YesNo => Footer::new()
                            .navigate(kb)
                            .keys([format!("1-{digits}")], "pick", HintRank::Extra),
                    };
                footer
                    .bound(kb, &["tui.select.confirm"], enter, HintRank::Core)
                    .bound(kb, &["tui.select.cancel"], back, HintRank::Core)
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use pa_types::question::Choice;

    use super::*;
    use crate::theme::ColorMode;

    fn kb() -> KeybindingsManager {
        KeybindingsManager::new()
    }

    fn question(kind: QuestionKind, choices: &[&str], default: &[&str]) -> Question {
        Question {
            id: "q1".to_string(),
            first: QuestionItem {
                key: None,
                text: "Which store should the session cache use?".to_string(),
                kind,
                choices: choices.iter().copied().map(Choice::plain).collect(),
                default: default.iter().map(ToString::to_string).collect(),
                allow_other: false,
                cards: Vec::new(),
            },
            more: Vec::new(),
            context: None,
            timeout_seconds: None,
            expires_at_ms: None,
        }
    }

    fn rows(prompt: &QuestionPrompt, width: usize) -> Vec<String> {
        let theme = Theme::builtin("prime", ColorMode::TrueColor);
        prompt
            .render(&theme, width, &kb(), 0)
            .iter()
            .map(|line| line.iter().map(|span| span.content.as_str()).collect())
            .collect()
    }

    fn answered(answer: &[&str]) -> QuestionAction {
        QuestionAction::Reply(QuestionReply::Answered {
            values: FormValues {
                answer: answer.iter().map(ToString::to_string).collect(),
                ..FormValues::default()
            },
        })
    }

    /// One choice: numbered radios with the default selected; Down moves, Enter answers the
    /// selected row, a digit answers its row at once, Esc declines, and Ctrl+C is left to the app
    /// (it interrupts the turn).
    #[test]
    fn a_single_choice_question_renders_numbered_radios_and_answers_by_key_or_digit() {
        let mut prompt = QuestionPrompt::new(question(
            QuestionKind::Single,
            &["sqlite", "redis"],
            &["sqlite"],
        ));
        let pad = |row: &str| format!("{row:<60}");
        assert_eq!(
            rows(&prompt, 60),
            vec![
                String::new(),
                "  ? Which store should the session cache use?".to_string(),
                String::new(),
                pad("\u{203a} (\u{2022}) 1. sqlite"),
                pad("  ( ) 2. redis"),
                String::new(),
                "  \u{2191}/\u{2193} navigate \u{b7} 1-2 pick \u{b7} Enter answer \u{b7} Esc decline"
                    .to_string(),
            ]
        );
        assert_eq!(prompt.handle_key("down", &kb()), QuestionAction::Handled);
        assert_eq!(prompt.handle_key("enter", &kb()), answered(&["redis"]));
        assert_eq!(prompt.handle_key("1", &kb()), answered(&["sqlite"]));
        assert_eq!(prompt.handle_key("3", &kb()), QuestionAction::Handled);
        assert_eq!(
            prompt.handle_key("escape", &kb()),
            QuestionAction::Reply(QuestionReply::Declined)
        );
        assert_eq!(
            prompt.handle_key("ctrl+c", &kb()),
            QuestionAction::PassThrough
        );
        // App chords (Ctrl+O, the todo toggle) stay the app's; a named key stops here.
        assert_eq!(
            prompt.handle_key("alt+t", &kb()),
            QuestionAction::PassThrough
        );
        assert_eq!(
            prompt.handle_key("pageDown", &kb()),
            QuestionAction::Handled
        );
    }

    /// Several choices: Space or a digit toggles, Enter answers every checked row; the timeout
    /// counts down from the host's deadline.
    #[test]
    fn a_multi_choice_question_toggles_and_counts_down() {
        let mut prompt =
            QuestionPrompt::new(question(QuestionKind::Multi, &["a", "b", "c"], &["b"]));
        prompt.question.timeout_seconds = Some(30);
        prompt.question.expires_at_ms = Some(30_000);
        let theme = Theme::builtin("prime", ColorMode::TrueColor);
        let at = |now_ms: u64| -> Vec<String> {
            prompt
                .render(&theme, 72, &kb(), now_ms)
                .iter()
                .map(|line| line.iter().map(|span| span.content.as_str()).collect())
                .collect()
        };
        let pad = |row: &str| format!("{row:<72}");
        assert_eq!(
            at(6_500),
            vec![
                String::new(),
                "  ? Which store should the session cache use?".to_string(),
                String::new(),
                pad("  [ ] 1. a"),
                pad("\u{203a} [x] 2. b"),
                pad("  [ ] 3. c"),
                "  Continues with b in 24s".to_string(),
                String::new(),
                "  \u{2191}/\u{2193} navigate \u{b7} Space/1-3 toggle \u{b7} N note \u{b7} Enter answer \u{b7} Esc decline"
                    .to_string(),
            ]
        );
        assert_eq!(at(29_001)[6], "  Continues with b in 1s");
        prompt.handle_key("down", &kb());
        prompt.handle_key("space", &kb());
        prompt.handle_key("1", &kb());
        assert_eq!(
            prompt.handle_key("enter", &kb()),
            answered(&["a", "b", "c"])
        );
    }

    /// `Other…`: Enter (or its digit) opens the text field under the choices, Enter answers the
    /// typed text (with the checked choices on a multi question), Esc goes back to the choices.
    #[test]
    fn the_other_row_takes_a_typed_answer() {
        let mut prompt = QuestionPrompt::new(question(QuestionKind::Single, &["yes", "no"], &[]));
        prompt.question.first.allow_other = true;
        prompt.handle_key("3", &kb());
        let rule = "\u{2500}".repeat(48);
        let pad = |row: &str| format!("{row:<48}");
        assert_eq!(
            rows(&prompt, 48),
            vec![
                String::new(),
                "  ? Which store should the session cache use?".to_string(),
                String::new(),
                pad("  ( ) 1. yes"),
                pad("  ( ) 2. no"),
                pad("\u{203a}     3. Other\u{2026}"),
                String::new(),
                rule.clone(),
                pad(" >  Type your answer"),
                rule,
                String::new(),
                "  Enter answer \u{b7} Esc back".to_string(),
            ]
        );
        assert_eq!(prompt.handle_key("enter", &kb()), QuestionAction::Handled);
        for key in ["l", "a", "t", "e", "r"] {
            prompt.handle_key(key, &kb());
        }
        assert_eq!(prompt.handle_key("escape", &kb()), QuestionAction::Handled);
        assert_eq!(prompt.handle_key("up", &kb()), QuestionAction::Handled);
        assert_eq!(prompt.handle_key("down", &kb()), QuestionAction::Handled);
        assert_eq!(prompt.handle_key("enter", &kb()), QuestionAction::Handled);
        assert_eq!(prompt.handle_key("enter", &kb()), answered(&["later"]));

        let mut multi = QuestionPrompt::new(question(QuestionKind::Multi, &["a", "b"], &["a"]));
        multi.question.first.allow_other = true;
        assert_eq!(multi.click_row(2), QuestionAction::Handled);
        multi.paste("z");
        assert_eq!(multi.handle_key("enter", &kb()), answered(&["a", "z"]));
    }

    /// Free text: the default prefills the field, typing edits it, Enter answers the text (an
    /// empty field answers nothing).
    #[test]
    fn a_text_question_takes_typed_text() {
        let mut prompt = QuestionPrompt::new(question(QuestionKind::Text, &[], &["keep going"]));
        let rule = "\u{2500}".repeat(40);
        assert_eq!(
            rows(&prompt, 40),
            vec![
                String::new(),
                "  ? Which store should the session cache".to_string(),
                "    use?".to_string(),
                String::new(),
                rule.clone(),
                format!("{:<40}", " > keep going"),
                rule,
                String::new(),
                "  Enter answer \u{b7} Esc decline".to_string(),
            ]
        );
        prompt.handle_key("space", &kb());
        prompt.handle_key("!", &kb());
        assert_eq!(
            prompt.handle_key("enter", &kb()),
            answered(&["keep going !"])
        );
        let mut empty = QuestionPrompt::new(question(QuestionKind::Text, &[], &[]));
        assert_eq!(empty.handle_key("enter", &kb()), QuestionAction::Handled);
    }

    fn item(key: &str, text: &str, kind: QuestionKind) -> QuestionItem {
        QuestionItem {
            key: Some(key.to_string()),
            text: text.to_string(),
            kind,
            choices: Vec::new(),
            default: Vec::new(),
            allow_other: false,
            cards: Vec::new(),
        }
    }

    /// A form of three: a choice with a description and a recommendation, a yes/no, a deck.
    fn form() -> Question {
        Question {
            id: "q1".to_string(),
            first: QuestionItem {
                choices: vec![
                    Choice {
                        value: "pg".to_string(),
                        label: Some("Postgres".to_string()),
                        description: Some("in compose".to_string()),
                    },
                    Choice::plain("sqlite"),
                ],
                default: vec!["pg".to_string()],
                ..item("db", "Which database?", QuestionKind::Single)
            },
            more: vec![
                item("tests", "Run the slow suite?", QuestionKind::YesNo),
                QuestionItem {
                    cards: vec!["a.rs".to_string(), "b.rs".to_string(), "c.rs".to_string()],
                    ..item("files", "Keep these files?", QuestionKind::Deck)
                },
            ],
            context: Some("The cache needs a **store**.".to_string()),
            timeout_seconds: None,
            expires_at_ms: None,
        }
    }

    /// A form walks one question at a time: the context on top, the recommendation
    /// preselected with its description trailing, answered questions folded to their answers,
    /// the rest counted; a deck takes right/left/up/down and Enter sends every answer.
    #[test]
    fn a_form_walks_its_questions_and_folds_the_answered_ones() {
        let mut prompt = QuestionPrompt::new(form());
        let pad = |row: &str| format!("{row:<60}");
        assert_eq!(
            rows(&prompt, 60)[..9],
            [
                String::new(),
                "    The cache needs a store.".to_string(),
                String::new(),
                "  ? Which database? (1/3)".to_string(),
                String::new(),
                pad("\u{203a} (\u{2022}) 1. Postgres                                 in compose"),
                pad("  ( ) 2. sqlite"),
                "  2 more questions".to_string(),
                String::new(),
            ]
        );
        assert_eq!(prompt.handle_key("enter", &kb()), QuestionAction::Handled);
        assert_eq!(prompt.handle_key("2", &kb()), QuestionAction::Handled);
        let deck = rows(&prompt, 60);
        assert_eq!(
            deck[3..9],
            [
                "  \u{2713} Which database? \u{2192} Postgres".to_string(),
                "  \u{2713} Run the slow suite? \u{2192} No".to_string(),
                "  ? Keep these files? (3/3)".to_string(),
                String::new(),
                "  Card 1/3".to_string(),
                "    a.rs".to_string(),
            ]
        );
        for key in ["right", "left", "down", "left", "up"] {
            assert_eq!(prompt.handle_key(key, &kb()), QuestionAction::Handled);
        }
        assert_eq!(
            rows(&prompt, 60)[7..9],
            [
                "  Every card is called".to_string(),
                "  1 yes \u{b7} 1 no \u{b7} 1 skipped".to_string(),
            ]
        );
        assert_eq!(
            prompt.handle_key("enter", &kb()),
            QuestionAction::Reply(QuestionReply::Answered {
                values: FormValues {
                    answer: vec!["pg".to_string()],
                    more: vec![
                        vec!["no".to_string()],
                        vec!["yes".to_string(), "no".to_string(), "skip".to_string()],
                    ],
                    notes: Vec::new(),
                },
            })
        );
    }

    /// `n` writes a note on the selected option, which comes back with the answers; a letter
    /// the panel does not use starts the user's own message, ending the form with the answers
    /// given so far; each key's draft carries the current values.
    #[test]
    fn notes_ride_the_answers_and_typing_interrupts_with_the_answers_so_far() {
        let mut prompt = QuestionPrompt::new(form());
        prompt.handle_key("down", &kb());
        assert_eq!(prompt.handle_key("n", &kb()), QuestionAction::Handled);
        prompt.paste("only for tests");
        assert_eq!(prompt.handle_key("enter", &kb()), QuestionAction::Handled);
        assert!(rows(&prompt, 60)
            .iter()
            .any(|row| row.starts_with("\u{203a} (\u{2022}) 2. sqlite")
                && row.contains("\u{270e} note")));
        assert_eq!(prompt.handle_key("enter", &kb()), QuestionAction::Handled);
        let note = ChoiceNote {
            item: 0,
            choice: "sqlite".to_string(),
            note: "only for tests".to_string(),
            images: Vec::new(),
            image_handles: Vec::new(),
        };
        assert_eq!(
            prompt.draft(),
            QuestionReply::Draft {
                values: FormValues {
                    answer: vec!["sqlite".to_string()],
                    // The current question as it stands; the deck, not reached yet, its
                    // recommendation (none).
                    more: vec![vec!["yes".to_string()], Vec::new()],
                    notes: vec![note.clone()],
                },
            }
        );
        assert_eq!(
            prompt.handle_key("w", &kb()),
            QuestionAction::Interrupt(QuestionReply::Interrupted {
                values: FormValues {
                    answer: vec!["sqlite".to_string()],
                    more: vec![Vec::new(), Vec::new()],
                    notes: vec![note],
                },
            })
        );
    }

    /// The note editor takes images: each shows as the composer marks its own (`[image #N]`)
    /// under the note's text, the option's row counts them, and they ride the answers whole; a
    /// timed form hands each to the host as it is attached, its drafts name them by handle, and
    /// an image whose edit is dropped is released.
    #[test]
    fn a_note_shows_its_images_as_the_composer_marks_them() {
        let mut timed = form();
        timed.timeout_seconds = Some(30);
        let mut prompt = QuestionPrompt::new(timed);
        prompt.handle_key("down", &kb());
        prompt.handle_key("n", &kb());
        prompt.paste("see the sketch");
        let image = NoteImage {
            mime_type: "image/png".to_string(),
            data: "cG5n".to_string(),
        };
        assert_eq!(prompt.attach_note_image(image.clone()), 1);
        let attached = prompt.take_image_replies();
        let noting = rows(&prompt, 60);
        assert!(
            noting.iter().any(|row| row.trim_end() == "  [image #1]"),
            "{noting:#?}"
        );
        prompt.handle_key("enter", &kb());
        let row = rows(&prompt, 60)
            .into_iter()
            .find(|row| row.contains("2. sqlite"))
            .unwrap_or_default();
        // A second image, attached to an edit the user then drops.
        prompt.handle_key("n", &kb());
        prompt.attach_note_image(image.clone());
        prompt.handle_key("escape", &kb());
        let dropped = prompt.take_image_replies();
        let note = ChoiceNote {
            item: 0,
            choice: "sqlite".to_string(),
            note: "see the sketch".to_string(),
            images: vec![image.clone()],
            image_handles: Vec::new(),
        };
        let QuestionReply::Draft { values: draft } = prompt.draft() else {
            panic!("a draft");
        };
        assert_eq!(
            (
                attached,
                dropped,
                row.contains("\u{270e} note \u{b7} 1 image"),
                draft.notes,
                prompt.handle_key("w", &kb()),
            ),
            (
                vec![QuestionReply::AttachNoteImage {
                    handle: "note-image-1".to_string(),
                    image: image.clone(),
                }],
                vec![
                    QuestionReply::AttachNoteImage {
                        handle: "note-image-2".to_string(),
                        image,
                    },
                    QuestionReply::ReleaseNoteImage {
                        handle: "note-image-2".to_string(),
                    },
                ],
                true,
                vec![ChoiceNote {
                    images: Vec::new(),
                    image_handles: vec!["note-image-1".to_string()],
                    ..note.clone()
                }],
                QuestionAction::Interrupt(QuestionReply::Interrupted {
                    values: FormValues {
                        answer: Vec::new(),
                        more: vec![Vec::new(), Vec::new()],
                        notes: vec![note],
                    },
                }),
            )
        );
    }
}
