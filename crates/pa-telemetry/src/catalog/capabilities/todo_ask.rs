//! One event shared by two capabilities: `todo` owns its `todo_*` counts, `ask` its
//! `question_*` counts. It is emitted before `agent session ended`, the others after it.

use super::super::{count, required, uuid, EventRule};

/// The kernel `todo.*` and `ask(...)` adoption counters for one session (v2), emitted at session
/// close beside `agent session ended` (which sits at the 128-key cap) when the session used
/// either or ran a turn of 4 or more cells where the todo reminder watches (a root session a
/// user can see): `multi_cell_turn_count` counts those turns, the adoption's denominator.
/// `todo_reminder_count` counts the `[todo-reminder]` rows the model was sent, and
/// `todo_set_after_reminder_count` the reminders the model answered with a list change.
/// `todo_turn_end_reminder_count` counts the turn-end reminders that continued a run with open
/// items, `todo_turn_end_continue_count` those the model answered with another cell, and the
/// `_headless_count` pair the same two in a run no user watches (a print, json or RPC run, a
/// subagent), each also in the total; `todo_item_dropped_count` counts the items marked
/// `dropped`. `question_item_count` counts the
/// questions asked (a form's every question), `question_interrupted_count` the forms the user
/// left for a message of their own, `question_note_count` the notes they wrote on options, and
/// `question_note_image_count` those notes that carry images;
/// `question_timed_out_note_image_count` counts the note images a timed-out form kept (its
/// draft named them by handle), and `question_note_image_described_count` the note images
/// described as text for a session whose model takes no images.
/// Counts only: never item text, a
/// question, a choice, or an answer.
pub(in crate::catalog) const AGENT_TODOS_AND_QUESTIONS: EventRule = EventRule {
    name: "agent todos and questions",
    since: 2,
    properties: &[
        ("session_id", required(uuid())),
        ("todo_list_set_count", required(count())),
        ("todo_item_done_count", required(count())),
        ("todo_reminder_count", required(count())),
        ("todo_set_after_reminder_count", required(count())),
        ("multi_cell_turn_count", required(count())),
        ("todo_item_dropped_count", required(count())),
        ("todo_turn_end_reminder_count", required(count())),
        ("todo_turn_end_continue_count", required(count())),
        ("todo_turn_end_reminder_headless_count", required(count())),
        ("todo_turn_end_continue_headless_count", required(count())),
        ("question_asked_count", required(count())),
        ("question_answered_count", required(count())),
        ("question_declined_count", required(count())),
        ("question_timed_out_count", required(count())),
        ("question_no_user_count", required(count())),
        ("question_cancelled_count", required(count())),
        ("question_interrupted_count", required(count())),
        ("question_item_count", required(count())),
        ("question_note_count", required(count())),
        ("question_note_image_count", required(count())),
        ("question_timed_out_note_image_count", required(count())),
        ("question_note_image_described_count", required(count())),
    ],
};
