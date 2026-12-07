//! The `question.ask` / `question.cancel` host requests: one open question per session, paired
//! with the surface's reply.
//!
//! `question.ask {id, items: [{key?, text, kind, choices?, default?, cards?}], context?,
//! timeoutSeconds?}` opens one form: a kernel `ask` of one question sends one item without a
//! key, a form of several sends each with its key. A choice is a string or `{value, label?,
//! description?}`; a choice question also takes the user's own typed answer (`allowOther`). It
//! replies `{status, answer, more, notes}` once the question settles (`answer` the first
//! question's, `more` the others' in order, `notes` the user's notes on options):
//! - no surface, or nobody attached who can answer: `no_user` at once, with the defaults;
//! - the user replied: `answered` (their answers) or `declined` (none);
//! - the user started a message of their own: `interrupted`, with the answers given so far;
//! - `timeoutSeconds` elapsed: `timed_out`, with the user's current values, else the defaults
//!   (each draft the surface sends records them and starts the countdown over);
//! - every capable client detached while it waited: `no_user`, with the defaults;
//! - `question.cancel {id}` (the kernel cell was interrupted) or the session closed: `cancelled`.
//!
//! The wait parks on the reply channel, the deadline, and the presence notification: no
//! polling, no model calls while the user thinks.
//!
//! A note may carry images (the TUI's note editor takes them as its composer does), each at
//! most the composer's [`MAX_ATTACHED_IMAGE_BYTES`] and refused past it in the composer's words.
//! They never reach the kernel's Scheme: the reply names each by a handle (`image #1`, numbered
//! across the form's notes), the hub keeps them, and the asking cell takes them with
//! `question.note_images {handles, described?}` and attaches them to itself as `attach-image`
//! does, or, on a session whose model takes no images (`described: true`), has them described
//! as text as `attach-image` does.
//!
//! A timed form's drafts name a note's images by handle, never by their bytes (a draft is sent at
//! every key): the surface sends each image once as it is attached (`attach_note_image {handle,
//! image}`, checked against the same limit then), the open question holds it, and a timeout
//! resolves the draft's handles to the held images; `release_note_image {handle}` lets one go.
//! However the question closes, the held images go with it: a submitted answer carries its own.

use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{anyhow, bail};
use pa_types::question::{
    image_too_large, Choice, FormValues, NoteImage, Question, QuestionItem, QuestionKind,
    QuestionReply, QuestionStatus, MAX_ATTACHED_IMAGE_BYTES, NO, SKIP, YES,
};
use serde_json::{json, Value};
use tokio::sync::mpsc;

use super::{lock, InteractionEvent, InteractionHub};
use crate::kernel::shared::{host_handler, HostRequestHandlers};

/// The most choices one question offers.
const MAX_CHOICES: usize = 20;

/// The most questions one form holds.
const MAX_ITEMS: usize = 20;

/// The most cards one deck holds.
const MAX_CARDS: usize = 50;

/// The longest question, card, label or description text, in characters.
const MAX_QUESTION_CHARS: usize = 2_000;

/// The longest context text, in characters.
const MAX_CONTEXT_CHARS: usize = 20_000;

/// The longest note, in characters.
const MAX_NOTE_CHARS: usize = 2_000;

/// The longest timeout a question may set (one day).
const MAX_TIMEOUT_SECONDS: u64 = 86_400;

/// The longest handle a surface names a held note image by, in characters.
const MAX_HANDLE_CHARS: usize = 200;

/// The open question, the channel its replies reach the waiting side through, and the note
/// images the surface attached to it, by handle, for its drafts to name.
pub(super) struct OpenQuestion {
    pub(super) question: Question,
    replies: mpsc::UnboundedSender<Settled>,
    held_images: BTreeMap<String, NoteImage>,
}

/// What reaches the waiting side.
enum Settled {
    Reply(QuestionReply),
    Cancelled,
}

pub(super) fn register(hub: &Arc<InteractionHub>, handlers: &mut HostRequestHandlers) {
    let ask_hub = Arc::clone(hub);
    handlers.register(
        "question.ask",
        host_handler(move |payload| {
            let hub = Arc::clone(&ask_hub);
            async move {
                let question = parse_question(&payload.data)?;
                // An earlier form's images its cell never took go with this form's opening.
                lock(&hub.note_images).clear();
                let (status, mut values) = ask(&hub, question).await?;
                // Each note's images stay with the hub; the reply names them by handle.
                let mut named_by_note = Vec::new();
                {
                    let mut kept = lock(&hub.note_images);
                    for note in &mut values.notes {
                        let named: Vec<String> = std::mem::take(&mut note.images)
                            .into_iter()
                            .map(|image| {
                                let handle = format!("image #{}", kept.len() + 1);
                                kept.insert(handle.clone(), image);
                                handle
                            })
                            .collect();
                        named_by_note.push(named);
                    }
                }
                // `{status, answer}`, with `more` and `notes` when a form has them.
                let mut reply = serde_json::to_value(values)?;
                reply["status"] = json!(status.slug());
                if let Some(notes) = reply.get_mut("notes").and_then(Value::as_array_mut) {
                    for (note, named) in notes.iter_mut().zip(named_by_note) {
                        if !named.is_empty() {
                            note["images"] = json!(named);
                        }
                    }
                }
                Ok(reply)
            }
        }),
    );
    let images_hub = Arc::clone(hub);
    handlers.register(
        "question.note_images",
        host_handler(move |payload| {
            let hub = Arc::clone(&images_hub);
            async move {
                let wanted = payload
                    .data
                    .get("handles")
                    .and_then(Value::as_array)
                    .ok_or_else(|| anyhow!("question.note_images requires handles"))?;
                let mut kept = lock(&hub.note_images);
                let images = wanted
                    .iter()
                    .map(|handle| {
                        let handle = handle.as_str().unwrap_or_default();
                        let image = kept
                            .remove(handle)
                            .ok_or_else(|| anyhow!("no note image is kept as \"{handle}\""))?;
                        Ok(json!({ "handle": handle, "mimeType": image.mime_type, "data": image.data }))
                    })
                    .collect::<anyhow::Result<Vec<Value>>>()?;
                // Taken to be described as text: the session's model takes no images.
                let described = payload
                    .data
                    .get("described")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                if let Some(counters) = hub.counters().filter(|_| described) {
                    counters.note_capability(
                        "question_note_image_described_count",
                        u64::try_from(images.len()).unwrap_or(u64::MAX),
                    );
                }
                Ok(json!({ "images": images }))
            }
        }),
    );
    let cancel_hub = Arc::clone(hub);
    handlers.register(
        "question.cancel",
        host_handler(move |payload| {
            let hub = Arc::clone(&cancel_hub);
            async move {
                let id = payload
                    .data
                    .get("id")
                    .and_then(Value::as_str)
                    .ok_or_else(|| anyhow!("question.cancel requires an id"))?;
                cancel(&hub, Some(id));
                Ok(json!({}))
            }
        }),
    );
}

/// The form's defaults: every question's recommendation.
fn defaults(question: &Question) -> FormValues {
    FormValues {
        answer: question.first.default.clone(),
        more: question
            .more
            .iter()
            .map(|item| item.default.clone())
            .collect(),
        notes: Vec::new(),
    }
}

/// The deadline `seconds` from now, on the clock and as epoch milliseconds for the surfaces.
fn deadline(seconds: u64) -> (tokio::time::Instant, u64) {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default();
    (
        tokio::time::Instant::now() + Duration::from_secs(seconds),
        u64::try_from(now.as_millis()).unwrap_or(u64::MAX) + seconds * 1000,
    )
}

/// Open `question`, wait for it to settle, and announce the close.
#[tracing::instrument(skip_all, fields(items = question.item_count()))]
pub(super) async fn ask(
    hub: &InteractionHub,
    mut question: Question,
) -> anyhow::Result<(QuestionStatus, FormValues)> {
    note(hub, &question, None);
    let Some(surface) = hub
        .surface
        .clone()
        .filter(|surface| surface.user_available())
    else {
        note(hub, &question, Some(QuestionStatus::NoUser));
        return Ok((QuestionStatus::NoUser, defaults(&question)));
    };
    // Every surface counts down to the host's deadline, a reattached one included.
    let mut due = question.timeout_seconds.map(deadline);
    question.expires_at_ms = due.map(|(_, at_ms)| at_ms);
    let (sender, mut replies) = mpsc::unbounded_channel();
    {
        let mut open = lock(&hub.question);
        if let Some(open) = open.as_ref() {
            bail!(
                "another question (\"{}\") is still waiting for the user; let it settle before asking again",
                open.question.id
            );
        }
        *open = Some(OpenQuestion {
            question: question.clone(),
            replies: sender,
            held_images: BTreeMap::new(),
        });
    }
    hub.publish(InteractionEvent::QuestionOpened(question.clone()));
    let mut draft: Option<FormValues> = None;
    let (status, mut values) = loop {
        // Register for the presence notification before reading availability, so a detach
        // between the read and the wait still wakes this loop.
        let presence = hub.presence.notified();
        tokio::pin!(presence);
        presence.as_mut().enable();
        if !surface.user_available() {
            break (QuestionStatus::NoUser, defaults(&question));
        }
        tokio::select! {
            settled = replies.recv() => match settled.unwrap_or(Settled::Cancelled) {
                Settled::Reply(QuestionReply::Answered { values }) => {
                    break (QuestionStatus::Answered, values);
                }
                Settled::Reply(QuestionReply::Declined) => {
                    break (QuestionStatus::Declined, FormValues::default());
                }
                Settled::Reply(QuestionReply::Interrupted { values }) => {
                    break (QuestionStatus::Interrupted, values);
                }
                Settled::Reply(QuestionReply::Draft { values }) => {
                    // The user is at the form: the countdown starts over, and every surface
                    // follows the new deadline.
                    draft = Some(values);
                    if let Some(seconds) = question.timeout_seconds {
                        due = Some(deadline(seconds));
                        question.expires_at_ms = due.map(|(_, at_ms)| at_ms);
                        if let Some(open) = lock(&hub.question).as_mut() {
                            open.question.expires_at_ms = question.expires_at_ms;
                        }
                        hub.publish(InteractionEvent::QuestionOpened(question.clone()));
                    }
                }
                // `answer` holds and releases images itself; they never reach this side.
                Settled::Reply(
                    QuestionReply::AttachNoteImage { .. } | QuestionReply::ReleaseNoteImage { .. },
                ) => {}
                Settled::Cancelled => break (QuestionStatus::Cancelled, FormValues::default()),
            },
            // Without a timeout the branch is disabled: the question waits for the user.
            () = tokio::time::sleep_until(due.map_or_else(tokio::time::Instant::now, |(at, _)| at)),
                if due.is_some() => {
                break (
                    QuestionStatus::TimedOut,
                    draft.take().unwrap_or_else(|| defaults(&question)),
                );
            }
            () = &mut presence => {}
        }
    };
    // A timeout or a lost user leaves the question open: withdraw it (a final reply settles it
    // by taking it already), and a timeout's draft takes the images it names from it.
    let withdrawn = {
        let mut open = lock(&hub.question);
        open.take_if(|open| open.question.id == question.id)
    };
    let timed_out_images = match (status, withdrawn) {
        (QuestionStatus::TimedOut, Some(mut withdrawn)) => {
            resolve_held_images(&mut values, &mut withdrawn.held_images)
        }
        _ => 0,
    };
    hub.publish(InteractionEvent::QuestionClosed {
        question_id: question.id.clone(),
        status,
    });
    note(hub, &question, Some(status));
    if let Some(counters) = hub.counters() {
        counters.note_capability(
            "question_note_count",
            u64::try_from(values.notes.len()).unwrap_or(u64::MAX),
        );
        counters.note_capability(
            "question_note_image_count",
            u64::try_from(
                values
                    .notes
                    .iter()
                    .filter(|note| !note.images.is_empty())
                    .count(),
            )
            .unwrap_or(u64::MAX),
        );
        counters.note_capability(
            "question_timed_out_note_image_count",
            u64::try_from(timed_out_images).unwrap_or(u64::MAX),
        );
    }
    Ok((status, values))
}

pub(super) fn answer(
    hub: &InteractionHub,
    question_id: &str,
    mut reply: QuestionReply,
) -> anyhow::Result<()> {
    let mut open = lock(&hub.question);
    let Some(current) = open.as_mut().filter(|open| open.question.id == question_id) else {
        bail!("question \"{question_id}\" is not open");
    };
    let complete = match &reply {
        QuestionReply::Answered { values } => {
            check_values(&current.question, values, Completeness::Whole)?;
            true
        }
        QuestionReply::Interrupted { values } => {
            check_values(&current.question, values, Completeness::Partial)?;
            true
        }
        QuestionReply::Draft { values } => {
            check_values(&current.question, values, Completeness::Partial)?;
            false
        }
        QuestionReply::Declined => true,
        // The image is checked now, as the user attaches it, not when the form is sent.
        QuestionReply::AttachNoteImage { handle, image } => {
            if handle.is_empty() || handle.chars().count() > MAX_HANDLE_CHARS {
                bail!("a note image's handle is 1 to {MAX_HANDLE_CHARS} characters");
            }
            check_image(image)?;
            current.held_images.insert(handle.clone(), image.clone());
            return Ok(());
        }
        QuestionReply::ReleaseNoteImage { handle } => {
            current.held_images.remove(handle);
            return Ok(());
        }
    };
    if complete {
        if let Some(mut current) = open.take() {
            // A submitted answer may name held images too; the rest go with the question.
            if let QuestionReply::Answered { values } | QuestionReply::Interrupted { values } =
                &mut reply
            {
                resolve_held_images(values, &mut current.held_images);
            }
            // The asking task may have just settled on its own; the reply then goes nowhere.
            let _ = current.replies.send(Settled::Reply(reply));
        }
    } else {
        let _ = current.replies.send(Settled::Reply(reply));
    }
    Ok(())
}

/// Move the held images each of `values`' notes names by handle into the note's images, after
/// those it carries; a handle nothing holds (its attach never arrived, or was refused) is
/// skipped. Returns how many images moved.
fn resolve_held_images(values: &mut FormValues, held: &mut BTreeMap<String, NoteImage>) -> usize {
    let mut moved = 0;
    for note in &mut values.notes {
        for handle in std::mem::take(&mut note.image_handles) {
            match held.remove(&handle) {
                Some(image) => {
                    note.images.push(image);
                    moved += 1;
                }
                None => {
                    tracing::debug!(%handle, "a note names an image the question does not hold");
                }
            }
        }
    }
    moved
}

/// Settle the open question as cancelled: `id` names the question a kernel withdraws (a
/// different open question stays); `None` cancels whichever is open.
pub(super) fn cancel(hub: &InteractionHub, id: Option<&str>) {
    let mut open = lock(&hub.question);
    let matches = open
        .as_ref()
        .is_some_and(|open| id.is_none_or(|id| open.question.id == id));
    if !matches {
        return;
    }
    if let Some(current) = open.take() {
        let _ = current.replies.send(Settled::Cancelled);
    }
}

/// Count an ask as it opens (`status` `None`: its questions) and as it settles.
fn note(hub: &InteractionHub, question: &Question, status: Option<QuestionStatus>) {
    if let Some(counters) = hub.counters() {
        match status {
            None => counters.note_capability(
                "question_item_count",
                u64::try_from(question.item_count()).unwrap_or(u64::MAX),
            ),
            Some(status) => counters.note_question(status),
        }
    }
}

/// Whether every question must be answered (a submitted form) or some may be blank (the
/// answers so far, a draft).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Completeness {
    Whole,
    Partial,
}

fn check_values(
    question: &Question,
    values: &FormValues,
    completeness: Completeness,
) -> anyhow::Result<()> {
    if values.more.len() > question.more.len() {
        bail!("the reply answers more questions than the form asks");
    }
    for (index, item) in question.items().enumerate() {
        let answer = values.at(index);
        if answer.is_empty() && completeness == Completeness::Partial {
            continue;
        }
        check_answer(item, answer)?;
    }
    for note in &values.notes {
        let item = question
            .item(note.item)
            .ok_or_else(|| anyhow!("a note names question {} the form does not ask", note.item))?;
        if !item.has_choice(&note.choice) {
            bail!(
                "a note names \"{}\", which is not one of the choices",
                note.choice
            );
        }
        if (note.note.trim().is_empty() && note.images.is_empty() && note.image_handles.is_empty())
            || note.note.chars().count() > MAX_NOTE_CHARS
        {
            bail!("a note is 1 to {MAX_NOTE_CHARS} characters, or images");
        }
        for image in &note.images {
            check_image(image)?;
        }
    }
    Ok(())
}

/// The composer's limits on a note's image: one of its four types, at most its size.
fn check_image(image: &NoteImage) -> anyhow::Result<()> {
    if !matches!(
        image.mime_type.as_str(),
        "image/png" | "image/jpeg" | "image/gif" | "image/webp"
    ) {
        bail!(
            "a note's image is PNG, JPEG, GIF or WebP, not {}",
            image.mime_type
        );
    }
    let bytes = image.byte_len();
    if bytes > MAX_ATTACHED_IMAGE_BYTES {
        bail!("{}", image_too_large(bytes));
    }
    Ok(())
}

fn check_answer(item: &QuestionItem, answer: &[String]) -> anyhow::Result<()> {
    // The user's own typed answer: at most one, never blank, where the question takes one.
    let typed: Vec<&String> = answer
        .iter()
        .filter(|value| !item.has_choice(value))
        .collect();
    let typed_fits =
        item.allow_other && typed.len() <= 1 && typed.iter().all(|value| !value.trim().is_empty());
    match item.kind {
        QuestionKind::Text => {
            if answer.len() != 1 {
                bail!("a text answer is exactly one string");
            }
        }
        QuestionKind::Single => {
            if answer.len() != 1 || !(typed.is_empty() || typed_fits) {
                bail!("a single-choice answer is exactly one of the choices or one typed answer");
            }
        }
        QuestionKind::Multi => {
            if let Some(unknown) = typed.first().filter(|_| !typed_fits) {
                bail!("\"{unknown}\" is not one of the choices");
            }
        }
        QuestionKind::YesNo => {
            if !matches!(answer, [value] if value == YES || value == NO) {
                bail!("a yes/no answer is \"{YES}\" or \"{NO}\"");
            }
        }
        QuestionKind::Deck => {
            if answer.len() != item.cards.len()
                || answer
                    .iter()
                    .any(|value| value != YES && value != NO && value != SKIP)
            {
                bail!("a deck answer is \"{YES}\", \"{NO}\" or \"{SKIP}\" for each card");
            }
        }
    }
    Ok(())
}

fn checked_text<'a>(value: Option<&'a Value>, what: &str, limit: usize) -> anyhow::Result<&'a str> {
    let text = value
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .ok_or_else(|| anyhow!("ask requires a non-empty {what}"))?;
    if text.chars().count() > limit {
        bail!("a {what} is at most {limit} characters");
    }
    Ok(text)
}

fn strings(data: &Value, field: &str) -> anyhow::Result<Vec<String>> {
    match data.get(field) {
        None | Some(Value::Null) => Ok(Vec::new()),
        Some(Value::Array(values)) => values
            .iter()
            .map(|value| {
                value
                    .as_str()
                    .map(str::to_string)
                    .ok_or_else(|| anyhow!("ask {field} must be strings"))
            })
            .collect(),
        Some(_) => bail!("ask {field} must be a list of strings"),
    }
}

fn parse_choice(value: &Value) -> anyhow::Result<Choice> {
    let optional = |field: &str| -> anyhow::Result<Option<String>> {
        match value.get(field) {
            None | Some(Value::Null) => Ok(None),
            some => checked_text(some, &format!("choice {field}"), MAX_QUESTION_CHARS)
                .map(|text| Some(text.to_string())),
        }
    };
    match value {
        Value::String(choice) if !choice.trim().is_empty() => Ok(Choice::plain(choice.clone())),
        Value::Object(_) => Ok(Choice {
            value: checked_text(value.get("value"), "choice value", MAX_QUESTION_CHARS)?
                .to_string(),
            label: optional("label")?,
            description: optional("description")?,
        }),
        _ => bail!("an ask choice is a non-empty string or a choice with a value"),
    }
}

fn parse_item(data: &Value) -> anyhow::Result<QuestionItem> {
    let key = match data.get("key") {
        None | Some(Value::Null) => None,
        some => Some(checked_text(some, "question key", 200)?.to_string()),
    };
    let text = checked_text(data.get("text"), "question", MAX_QUESTION_CHARS)?;
    let kind = match data.get("kind").and_then(Value::as_str) {
        Some("text") => QuestionKind::Text,
        Some("single") => QuestionKind::Single,
        Some("multi") => QuestionKind::Multi,
        Some("yes_no") => QuestionKind::YesNo,
        Some("deck") => QuestionKind::Deck,
        _ => bail!("question kind must be text, single, multi, yes_no, or deck"),
    };
    let choices = match data.get("choices") {
        None | Some(Value::Null) => Vec::new(),
        Some(Value::Array(values)) => values
            .iter()
            .map(parse_choice)
            .collect::<anyhow::Result<Vec<_>>>()?,
        Some(_) => bail!("ask choices must be a list"),
    };
    let cards = strings(data, "cards")?;
    match kind {
        QuestionKind::Single | QuestionKind::Multi if choices.len() < 2 => {
            bail!("a choice question needs at least two choices")
        }
        QuestionKind::Text | QuestionKind::YesNo | QuestionKind::Deck if !choices.is_empty() => {
            bail!("only a choice question has choices")
        }
        QuestionKind::Deck if cards.is_empty() || cards.len() > MAX_CARDS => {
            bail!("a deck holds 1 to {MAX_CARDS} cards")
        }
        QuestionKind::Text | QuestionKind::Single | QuestionKind::Multi | QuestionKind::YesNo
            if !cards.is_empty() =>
        {
            bail!("only a deck has cards")
        }
        QuestionKind::Text
        | QuestionKind::Single
        | QuestionKind::Multi
        | QuestionKind::YesNo
        | QuestionKind::Deck => {}
    }
    if choices.len() > MAX_CHOICES {
        bail!("a question offers at most {MAX_CHOICES} choices");
    }
    if cards
        .iter()
        .any(|card| card.trim().is_empty() || card.chars().count() > MAX_QUESTION_CHARS)
    {
        bail!("a deck card is 1 to {MAX_QUESTION_CHARS} characters");
    }
    let mut unique: Vec<&str> = choices.iter().map(|choice| choice.value.as_str()).collect();
    unique.sort_unstable();
    unique.dedup();
    if unique.len() != choices.len() {
        bail!("ask choices must be distinct");
    }
    let item = QuestionItem {
        key,
        text: text.to_string(),
        default: strings(data, "default")?,
        // A choice question always offers the user's own answer beside the choices.
        allow_other: matches!(kind, QuestionKind::Single | QuestionKind::Multi),
        kind,
        choices,
        cards,
    };
    if !item.default.is_empty() {
        check_answer(&item, &item.default)
            .map_err(|error| anyhow!("ask default does not fit the question: {error}"))?;
    }
    Ok(item)
}

fn parse_question(data: &Value) -> anyhow::Result<Question> {
    let id = data
        .get("id")
        .and_then(Value::as_str)
        .filter(|id| !id.is_empty())
        .ok_or_else(|| anyhow!("question.ask requires an id"))?;
    let items = data
        .get("items")
        .and_then(Value::as_array)
        .filter(|items| !items.is_empty())
        .ok_or_else(|| anyhow!("ask requires at least one question"))?;
    if items.len() > MAX_ITEMS {
        bail!("an ask holds at most {MAX_ITEMS} questions");
    }
    let mut items = items
        .iter()
        .map(parse_item)
        .collect::<anyhow::Result<Vec<_>>>()?;
    if items.len() > 1 {
        let mut keys: Vec<&str> = Vec::new();
        for item in &items {
            let key = item
                .key
                .as_deref()
                .ok_or_else(|| anyhow!("each question of a form has a key"))?;
            if keys.contains(&key) {
                bail!("a form's question keys must be distinct; \"{key}\" repeats");
            }
            keys.push(key);
        }
    }
    let first = items.remove(0);
    Ok(Question {
        id: id.to_string(),
        first,
        more: items,
        context: match data.get("context") {
            None | Some(Value::Null) => None,
            some => Some(checked_text(some, "context", MAX_CONTEXT_CHARS)?.to_string()),
        },
        expires_at_ms: None,
        timeout_seconds: match data.get("timeoutSeconds") {
            None | Some(Value::Null) => None,
            Some(value) => Some(
                value
                    .as_u64()
                    .filter(|seconds| (1..=MAX_TIMEOUT_SECONDS).contains(seconds))
                    .ok_or_else(|| {
                        anyhow!("ask timeout must be 1 to {MAX_TIMEOUT_SECONDS} whole seconds")
                    })?,
            ),
        },
    })
}
