use super::*;
use crate::theme::{ColorMode, Theme};
use serde_json::json;

fn theme() -> Theme {
    Theme::builtin("prime", ColorMode::TrueColor)
}

fn cell_card(code: &str, details: Value, is_error: bool, partial: bool) -> ToolCallCard {
    ToolCallCard {
        id: "toolu_1".into(),
        name: "ipython".into(),
        args: json!({ "code": code }),
        started: true,
        result: Some(super::super::ToolResultView {
            content: vec![],
            details,
            is_error,
        }),
        result_partial: partial,
        ..Default::default()
    }
}

/// Render a card whose own detail matches the conversation level, with images shown.
fn render_card(card: &ToolCallCard, detail: Detail) -> Vec<Line> {
    render(
        card,
        0,
        detail,
        detail,
        crate::tool_card::BlockLevels::at(detail),
        &theme(),
        100,
        true,
    )
}

fn text_of(line: &Line) -> String {
    // The view drops a block header's click marker before the rows paint.
    let mut line = line.clone();
    crate::fold::strip(&mut line);
    line.iter().map(|s| s.content.as_str()).collect()
}

#[test]
fn done_cell_summary_line() {
    let card = cell_card(
        "print('visual parity ok')",
        json!({
            "status": "ok",
            "durationMs": 2,
            "stdout": "visual parity ok\n",
        }),
        false,
        false,
    );
    let lines = render_card(&card, Detail::Overview);
    assert_eq!(lines.len(), 1);
    let text = text_of(&lines[0]);
    assert!(
            text.contains("\u{2713} python \u{00b7} print('visual parity ok') \u{00b7} \u{2191} 1 \u{2193} 1 lines \u{00b7} 2ms"),
            "got: {text}"
        );
}

#[test]
fn error_cell_summary_line() {
    let card = cell_card(
        "raise ValueError('boom')",
        json!({
            "status": "error",
            "error": { "ename": "ValueError", "evalue": "boom", "traceback": [] },
        }),
        true,
        false,
    );
    let lines = render_card(&card, Detail::Overview);
    let text = text_of(&lines[0]);
    assert!(text.contains("\u{2717} python"), "got: {text}");
    assert!(text.contains("ValueError"), "got: {text}");
}

#[test]
fn expanded_renders_code_and_output() {
    let card = cell_card(
        "for i in range(3):\n    print(f'line {i}')",
        json!({
            "status": "ok",
            "durationMs": 3,
            "stdout": "line 0\nline 1\nline 2\n",
        }),
        false,
        false,
    );
    let lines = render_card(&card, Detail::All);
    let flat: Vec<String> = lines.iter().map(text_of).collect();
    assert!(
        flat[1].starts_with(" \u{2570}\u{2500} for i in range(3):"),
        "got: {flat:?}"
    );
    assert!(
        flat[2].starts_with("        print(f'line {i}')"),
        "got: {flat:?}"
    );
    assert_eq!(flat[3], "", "blank between code and output");
    assert!(flat[4].starts_with("  \u{203a} line 0"), "got: {flat:?}");
    assert!(flat[5].starts_with("    line 1"), "got: {flat:?}");
}

#[test]
fn expanded_error_cell_shows_traceback() {
    let card = cell_card(
        "raise ValueError('boom')",
        json!({
            "status": "error",
            "error": {
                "ename": "ValueError",
                "evalue": "boom",
                "traceback": ["Traceback (most recent call last):", "ValueError: boom"],
            },
        }),
        true,
        false,
    );
    let lines = render_card(&card, Detail::All);
    let flat: Vec<String> = lines.iter().map(text_of).collect();
    assert!(
        flat.iter().any(|row| row.contains("ValueError: boom")),
        "got: {flat:?}"
    );
}

#[test]
fn sent_agent_messages_render_below_the_code() {
    let details = json!({
        "status": "ok",
        "durationMs": 3,
        "sentAgentMessages": [{
            "id": "agentmsg_1",
            "message": "Ping.\nThen report back.",
            "deliveryStatus": "delivered",
            "receiverRole": "parent",
            "target": {
                "activeSessionId": "worker-active",
                "sessionId": "worker-session",
                "sessionName": "Worker",
            },
        }],
    });
    let card = cell_card(
        "await agent_message.send(\"Ping.\", receiver_role=\"parent\")",
        details,
        false,
        false,
    );
    let collapsed = render_card(&card, Detail::Overview);
    let flat: Vec<String> = collapsed.iter().map(text_of).collect();
    assert_eq!(flat.len(), 2, "top line + receipt summary: {flat:?}");
    assert!(
        flat[1]
            .trim_end()
            .starts_with(" \u{2709} Agent message \u{b7} \u{2191} Worker"),
        "got: {flat:?}"
    );
    assert!(!flat[1].contains("Ping."), "no body when collapsed");

    let expanded = render_card(&card, Detail::All);
    let flat: Vec<String> = expanded.iter().map(text_of).collect();
    let summary = flat
        .iter()
        .position(|row| row.contains("Agent message \u{b7} \u{2191} Worker"))
        .expect("summary row");
    assert_eq!(flat[summary - 1], "", "blank between code and receipt");
    assert_eq!(
        flat[summary].trim_end(),
        " \u{2709} Agent message \u{b7} \u{2191} Worker"
    );
    assert_eq!(flat[summary + 1], " \u{2570}\u{2500} Ping.");
    assert_eq!(flat[summary + 2], "    Then report back.");
    assert!(!flat.iter().any(|row| row.contains("agentmsg_1")));
    assert!(!flat.iter().any(|row| row.contains("deliveryStatus")));
}

#[test]
fn sent_agent_message_receipts_share_the_viewer_relative_arrow() {
    // Both receipt kinds render the shared `Agent message` label with
    // the outgoing `↑` arrow (the operator's 2026-09-25 directive).
    for delivery in ["delivered", "queued"] {
        let details = json!({
            "status": "ok",
            "sentAgentMessages": [{
                "id": "agentmsg_2",
                "message": "Ping.",
                "deliveryStatus": delivery,
                "receiverRole": "child",
                "target": { "activeSessionId": "worker-active", "sessionId": "worker-session" },
            }],
        });
        let card = cell_card("send()", details, false, false);
        let lines = render_card(&card, Detail::Overview);
        let text = text_of(&lines[1]);
        assert!(
            text.contains("\u{2709} Agent message \u{b7} \u{2191} worker-active"),
            "got: {text}"
        );
    }
    let details = json!({
        "status": "ok",
        "sentAgentMessages": [{
            "id": "agentmsg_3",
            "message": "Ping.",
            "deliveryStatus": "queued",
            "target": { "sessionId": "peer-session" },
        }],
    });
    let card = cell_card("send()", details, false, false);
    let lines = render_card(&card, Detail::Overview);
    assert!(
        text_of(&lines[1]).contains("Agent message \u{b7} \u{2191} peer-session"),
        "got: {}",
        text_of(&lines[1])
    );
    let details = json!({
        "status": "ok",
        "sentAgentMessages": [{ "id": "agentmsg_4" }, { "message": 1 }],
    });
    let card = cell_card("send()", details, false, false);
    let lines = render_card(&card, Detail::Overview);
    assert_eq!(lines.len(), 1, "malformed receipts skipped: {lines:?}");
}

#[test]
fn collapsed_stays_single_line() {
    let card = cell_card(
        "print(1)",
        json!({ "status": "ok", "stdout": "1\n" }),
        false,
        false,
    );
    let lines = render_card(&card, Detail::All);
    assert!(lines.len() > 1, "all mode expands rows");
    let collapsed = render_card(&card, Detail::Overview);
    let details = render_card(&card, Detail::Details);
    assert_eq!(collapsed.len(), 1);
    assert_eq!(details.len(), 1, "details mode keeps tool output collapsed");
}

#[test]
fn bash_cell_renders_bash_mode_line() {
    let card = cell_card(
        "%%bash\necho hi",
        json!({ "status": "ok", "durationMs": 8, "stdout": "hi\n" }),
        false,
        false,
    );
    let lines = render_card(&card, Detail::All);
    let flat: Vec<String> = lines.iter().map(text_of).collect();
    assert!(flat[0].contains("bash"), "got: {flat:?}");
    assert!(flat[1].contains("%%bash"), "got: {flat:?}");
    assert!(flat[2].contains("echo hi"), "got: {flat:?}");
}

#[test]
fn running_cell_summary_ticks_live_elapsed() {
    // The live timer (operator feature 2026-10-03): while the cell runs,
    // the duration slot ticks the elapsed since the execution start; the
    // kernel's `durationMs` lands in the same slot when the cell settles.
    let mut card = cell_card("time.sleep(2)", json!({ "status": "ok" }), false, true);
    card.started_at = Some(
        std::time::Instant::now()
            .checked_sub(std::time::Duration::from_millis(1500))
            .expect("the clock is past the start"),
    );
    let lines = render(
        &card,
        0,
        Detail::Overview,
        Detail::Overview,
        crate::tool_card::BlockLevels::at(Detail::Overview),
        &theme(),
        100,
        true,
    );
    let text = text_of(&lines[0]);
    assert!(text.contains("↑ 1 lines"), "got: {text}");
    // The duration slot ticks right after the line counts: the summary's
    // last segment is a live `<seconds>s` value, without pinning the
    // leading second (a descheduled render must not flake the shape).
    let duration_part = text.rsplit(" \u{00b7} ").next().unwrap_or_default();
    assert!(
        duration_part.ends_with('s') && duration_part.trim_end_matches('s').parse::<f64>().is_ok(),
        "the live duration ticks in its own slot: {text}"
    );
    assert!(!text.contains("Took "), "got: {text}");
}

#[test]
fn running_cell_long_preview_keeps_live_duration_visible() {
    // The summary clips from the right, so a preview that fills the width
    // would clip the ticking duration first: while the cell runs, the
    // preview shortens itself to keep the live duration on screen (the
    // settled card keeps its established layout, clipping the same way
    // it always has). The preview words stay under the noise-redaction
    // run length so the descriptor caps at its full 64 units.
    let code = format!("print('{}')", "lorem ipsum ".repeat(8));
    let mut card = cell_card(&code, json!({ "status": "ok" }), false, true);
    card.started_at = Some(
        std::time::Instant::now()
            .checked_sub(std::time::Duration::from_millis(1500))
            .expect("the clock is past the start"),
    );
    let lines = render(
        &card,
        0,
        Detail::Overview,
        Detail::Overview,
        crate::tool_card::BlockLevels::at(Detail::Overview),
        &theme(),
        80,
        true,
    );
    let text = text_of(&lines[0]);
    // Pre-fix this line is red: the row overflows to 95 columns and the
    // right clip eats the duration slot entirely, so the summary's last
    // segment is a fragment of the line counts, never a duration.
    let duration_part = text.rsplit(" \u{00b7} ").next().unwrap_or_default();
    assert!(
        duration_part.ends_with('s') && duration_part.trim_end_matches('s').parse::<f64>().is_ok(),
        "the live duration stays on screen as its own segment: {text}"
    );
    assert!(crate::width::str_width(&text) <= 80, "got: {text}");
    assert!(
        text.matches("lorem").count() < 8,
        "the preview gave the duration its room: {text}"
    );
}

#[test]
fn background_shell_duration_label_and_exit() {
    let code = "h = bash('sleep 0.1')";
    let details = json!({
        "status": "ok",
        "durationMs": 12,
        "result": "<BashHandle pid=421 running command='sleep 0.1'>",
    });
    let card = cell_card(code, details, false, false);
    let lines = render_card(&card, Detail::Overview);
    let text = text_of(&lines[0]);
    assert!(text.contains("cell 12ms"), "got: {text}");
    let details = json!({
        "status": "ok",
        "durationMs": 12,
        "result": "<BashHandle pid=421 exit_code=1 command='sleep 0.1'>",
    });
    let card2 = cell_card(code, details, false, false);
    let lines = render_card(&card2, Detail::Overview);
    let text = text_of(&lines[0]);
    assert!(text.contains("exit 1"), "got: {text}");
    assert!(text.contains("\u{2717}"), "got: {text}");
}

#[test]
fn aborted_cell_never_renders_done_from_a_stale_exit_code() {
    // The settle shape: a straggler's kept partial carries a background
    // shell that already exited 0, but the aborted stamp is the truth —
    // the turn cut the call off, so the summary renders the aborted
    // marker, never the success checkmark.
    let code = "h = bash('sleep 0.1')";
    let details = json!({
        "status": "ok",
        "durationMs": 12,
        "result": "<BashHandle pid=421 exit_code=0 command='sleep 0.1'>",
    });
    let mut card = cell_card(code, details, false, false);
    card.aborted = true;
    let lines = render(
        &card,
        0,
        Detail::Overview,
        Detail::Overview,
        crate::tool_card::BlockLevels::at(Detail::Overview),
        &theme(),
        100,
        true,
    );
    let text = text_of(&lines[0]);
    assert!(text.contains("\u{2717}"), "got: {text}");
    assert!(!text.contains("\u{2713}"), "got: {text}");
}

/// A cell that is still running and has printed nothing says so, not "no
/// output", which reads like a settled cell's result.
#[test]
fn a_running_cell_with_nothing_printed_says_it_is_running() {
    let card = ToolCallCard {
        result: None,
        ..cell_card("(bash \"make\")", Value::Null, false, false)
    };
    let lines = render_card(&card, Detail::All);
    let flat: Vec<String> = lines.iter().map(text_of).collect();
    assert_eq!(
        flat[flat.len() - 1].trim_end(),
        "  \u{203a} running \u{00b7} no output yet"
    );
}

/// A cell waiting for its command shows what it printed before the command,
/// then the command's newest lines as it writes them.
#[test]
fn a_cell_waiting_for_its_command_shows_the_commands_newest_output() {
    let newest: Vec<String> = (1..=12).map(|line| format!("line {line}")).collect();
    let card = ToolCallCard {
        name: "eval".into(),
        result: Some(super::super::ToolResultView {
            content: vec![json!({ "type": "text", "text": "building\n" })],
            details: json!({ "status": "ok", "runningCommand": { "output": newest.join("\n") } }),
            is_error: false,
        }),
        ..cell_card("(bash \"make\")", Value::Null, false, true)
    };
    let lines = render_card(&card, Detail::All);
    let flat: Vec<String> = lines
        .iter()
        .map(|line| text_of(line).trim_end().to_string())
        .collect();
    let output = flat
        .iter()
        .position(|row| row.contains("building"))
        .unwrap();
    assert_eq!(
        flat[output..],
        [
            "  \u{203a} building",
            "    command running \u{00b7} newest output",
            "    line 3",
            "    line 4",
            "    line 5",
            "    line 6",
            "    line 7",
            "    line 8",
            "    line 9",
            "    line 10",
            "    line 11",
            "    line 12",
        ]
    );
}

fn image_cell_card() -> ToolCallCard {
    use base64::Engine;
    let mut bytes = vec![0x89, b'P', b'N', b'G'];
    bytes.extend(vec![0u8; 12]);
    bytes.extend(8u32.to_be_bytes());
    bytes.extend(4u32.to_be_bytes());
    let png = base64::engine::general_purpose::STANDARD.encode(bytes);
    ToolCallCard {
        id: "toolu_1".into(),
        name: "ipython".into(),
        args: json!({ "code": "display(img)" }),
        started: true,
        result: Some(super::super::ToolResultView {
            content: vec![json!({ "type": "image", "data": png, "mimeType": "image/png" })],
            details: json!({ "status": "ok", "durationMs": 3 }),
            is_error: false,
        }),
        result_partial: false,
        ..Default::default()
    }
}

#[test]
fn shown_image_counts_render_below_the_cell() {
    let card = image_cell_card();
    let lines = render_card(&card, Detail::All);
    let flat: Vec<String> = lines.iter().map(text_of).collect();
    assert!(
        flat.iter()
            .any(|row| row.contains("1 image rendered below")),
        "got: {flat:?}"
    );
    assert!(
        flat.iter()
            .any(|row| row.contains("\u{2570}\u{2500} [image/png \u{b7} 8\u{d7}4]")),
        "got: {flat:?}"
    );
}

#[test]
fn hidden_image_counts_stay_hidden_with_no_rows() {
    let card = image_cell_card();
    let lines = render(
        &card,
        0,
        Detail::All,
        Detail::All,
        crate::tool_card::BlockLevels::at(Detail::All),
        &theme(),
        100,
        false,
    );
    let flat: Vec<String> = lines.iter().map(text_of).collect();
    assert!(
        flat.iter().any(|row| row.contains("1 image hidden")),
        "got: {flat:?}"
    );
    assert!(!flat.iter().any(|row| row.contains("[image/png")));
}

#[test]
fn no_output_placeholder() {
    let card = cell_card(
        "x = 1",
        json!({ "status": "ok", "durationMs": 4 }),
        false,
        false,
    );
    let lines = render_card(&card, Detail::All);
    let flat: Vec<String> = lines.iter().map(text_of).collect();
    assert!(
        flat.iter().any(|row| row.contains("no output")),
        "got: {flat:?}"
    );
}

#[test]
fn bash_dominated_cell_renders_as_bash() {
    let code =
        "r = await sh(\"\"\"\ncd crates/pa-tui\ncargo test -p pa-tui\n\"\"\")\nprint(r.output)";
    let card = cell_card(
        code,
        json!({
            "status": "ok",
            "durationMs": 2,
            "stdout": "ok\n",
            "bashCommands": {
                "first": "\ncd crates/pa-tui\ncargo test -p pa-tui\n",
                "count": 3,
                "lines": 4,
            },
        }),
        false,
        false,
    );
    let lines = render_card(&card, Detail::Overview);
    assert_eq!(lines.len(), 1);
    assert_eq!(
        text_of(&lines[0]),
        " \u{2713} bash \u{00b7} cargo test -p pa-tui \u{00b7} +2 more \u{00b7} \u{2191} 5 \u{2193} 1 lines \u{00b7} 2ms"
    );
    assert_eq!(
        bash_dominated_stats(&card),
        Some(BashCellStats {
            bash_lines: 4,
            cell_lines: 5,
            count: 3,
        })
    );
}

#[test]
fn transcript_reads_render_one_summary_row_below_the_summary() {
    let read = |returned: u64, first: u64, roles: &[&str]| json!({ "returned": returned, "first": first, "total": 17, "roles": roles });
    for (reads, summary) in [
        (
            json!([read(5, 12, &["user"])]),
            "read 5 messages (role user) #12\u{2013}#16 of 17",
        ),
        (
            json!([read(3, 0, &["*"]), read(10, 7, &["user", "assistant"])]),
            "read 13 messages in 2 reads",
        ),
        (
            json!([{ "returned": 10, "first": 30, "total": 40, "roles": ["*"], "agent": "worker-a" }]),
            "read 10 messages from worker-a #30\u{2013}#39 of 40",
        ),
    ] {
        let card = cell_card(
            "msgs = await rlm.session.messages(role='user')",
            json!({ "status": "ok", "durationMs": 40, "transcriptReads": reads }),
            false,
            false,
        );
        let rows: Vec<String> = render(
            &card,
            0,
            Detail::Overview,
            Detail::Overview,
            crate::tool_card::BlockLevels::at(Detail::Overview),
            &theme(),
            100,
            true,
        )
        .iter()
        .map(text_of)
        .collect();
        assert_eq!(
            rows[1..],
            [format!(" \u{2261} transcript \u{b7} {summary}")]
        );
        for detail in [Detail::Overview, Detail::All] {
            assert_eq!(
                count(
                    &card,
                    0,
                    detail,
                    detail,
                    crate::tool_card::BlockLevels::at(detail),
                    &theme(),
                    100,
                    true
                ),
                render(
                    &card,
                    0,
                    detail,
                    detail,
                    crate::tool_card::BlockLevels::at(detail),
                    &theme(),
                    100,
                    true
                )
                .len(),
                "the row count matches the painted rows"
            );
        }
    }
}

/// A cell that changed the todo list records it on its card, collapsed or not: the progress and
/// the current item, the next pending one between items, `all done` at the end.
#[test]
fn a_todo_change_renders_one_row_on_the_cell_card() {
    let item = |text: &str, status: &str| json!({ "id": text, "text": text, "status": status });
    for (items, summary) in [
        (
            json!([
                item("read", "done"),
                item("wire", "in_progress"),
                item("test", "pending")
            ]),
            "1/3 \u{b7} wire",
        ),
        (
            json!([item("read", "done"), item("wire", "pending")]),
            "1/2 \u{b7} next: wire",
        ),
        (json!([item("read", "done")]), "1/1 \u{b7} all done"),
        (json!([]), "cleared"),
    ] {
        let card = cell_card(
            "await todo.update('2', status='in_progress')",
            json!({ "status": "ok", "durationMs": 40, "todoList": { "items": items } }),
            false,
            false,
        );
        for detail in [Detail::Overview, Detail::All] {
            let rows: Vec<String> = render(
                &card,
                0,
                detail,
                detail,
                crate::tool_card::BlockLevels::at(detail),
                &theme(),
                100,
                true,
            )
            .iter()
            .map(text_of)
            .collect();
            let row = format!(" \u{2630} todos \u{b7} {summary}");
            if detail == Detail::Overview {
                assert_eq!(rows[1..], [row]);
            } else {
                assert!(rows.contains(&row), "{rows:?}");
            }
            assert_eq!(
                count(
                    &card,
                    0,
                    detail,
                    detail,
                    crate::tool_card::BlockLevels::at(detail),
                    &theme(),
                    100,
                    true
                ),
                rows.len(),
                "the row count matches the painted rows"
            );
        }
    }
}

/// A form's settled record lists each question with its answer when every one was answered,
/// and leads with its outcome when the user left it early.
#[test]
fn a_settled_form_lists_each_question_with_its_answer() {
    let form = |status: &str, second: &[&str]| {
        json!({ "text": "Which database?", "status": status, "answer": ["pg"], "items": [
            { "text": "Which database?", "answer": ["pg"] },
            { "text": "Run the slow suite?", "answer": second },
        ] })
    };
    let card = cell_card(
        "(ask (list (question 'db \"Which database?\") (question 'tests \"Run the slow suite?\" kind: 'yes-no)))",
        json!({ "status": "ok", "durationMs": 40, "questions": [
            form("answered", &["yes"]),
            form("interrupted", &[]),
        ] }),
        false,
        false,
    );
    let rows: Vec<String> = render(
        &card,
        0,
        Detail::Overview,
        Detail::Overview,
        crate::tool_card::BlockLevels::at(Detail::Overview),
        &theme(),
        48,
        true,
    )
    .iter()
    .map(text_of)
    .collect();
    assert_eq!(
        rows[rows.len() - 5..],
        [
            " \u{2713} Which database? \u{2192} pg",
            " \u{2713} Run the slow suite? \u{2192} yes",
            " ? 2 questions \u{2192} interrupted",
            " \u{2713} Which database? \u{2192} pg",
            " \u{b7} Run the slow suite? \u{2192} no answer",
        ]
    );
}

/// A cell's settled questions record on its card, collapsed or not, one row each: the question
/// and the answer, or how it settled without one; a long question gives way to the answer.
#[test]
fn settled_questions_render_one_row_each_on_the_cell_card() {
    let asked = |text: &str, status: &str, answer: &[&str]| json!({ "text": text, "status": status, "answer": answer });
    let card = cell_card(
        "r = await ask('Which database?', ['sqlite', 'postgres'])",
        json!({ "status": "ok", "durationMs": 40, "questions": [
            asked("Which database?", "answered", &["postgres"]),
            asked("Which checks?", "answered", &["fmt", "my own"]),
            asked("Proceed?", "timed_out", &["no"]),
            asked("Name it", "declined", &[]),
            asked("Ship it?", "no_user", &[]),
            asked("A question long enough that the row cannot hold it whole", "answered", &["yes"]),
        ] }),
        false,
        false,
    );
    let rows: Vec<String> = render(
        &card,
        0,
        Detail::Overview,
        Detail::Overview,
        crate::tool_card::BlockLevels::at(Detail::Overview),
        &theme(),
        48,
        true,
    )
    .iter()
    .map(text_of)
    .collect();
    assert_eq!(
        rows[1..],
        [
            " ? Which database? \u{2192} postgres",
            " ? Which checks? \u{2192} fmt, my own",
            " ? Proceed? \u{2192} timed out \u{b7} no",
            " ? Name it \u{2192} declined",
            " ? Ship it? \u{2192} no one to ask",
            " ? A question long enough that the row ca\u{2026} \u{2192} yes",
        ]
    );
    assert_eq!(
        count(
            &card,
            0,
            Detail::Overview,
            Detail::Overview,
            crate::tool_card::BlockLevels::at(Detail::Overview),
            &theme(),
            48,
            true
        ),
        rows.len()
    );
}

#[test]
fn bash_minority_cell_stays_python() {
    let code = "async def sh(cmd):\n    return await bash(cmd)\nr = await sh(\"ls\")\nprint(r.pid)";
    let card = cell_card(
        code,
        json!({
            "status": "ok",
            "durationMs": 5,
            "stdout": "0\n",
            "bashCommands": { "first": "ls", "count": 1, "lines": 1 },
        }),
        false,
        false,
    );
    let lines = render_card(&card, Detail::Overview);
    assert_eq!(lines.len(), 1);
    assert_eq!(
        text_of(&lines[0]),
        " \u{2713} python \u{00b7} r = await sh(\"ls\") \u{00b7} \u{2191} 4 \u{2193} 1 lines \u{00b7} 5ms"
    );
    assert_eq!(bash_dominated_stats(&card), None);
}

fn edit_cell_card() -> ToolCallCard {
    cell_card(
        "await edit.run('src/app.py', 'x = 1', 'x = 2')",
        json!({
            "status": "ok",
            "durationMs": 5,
            "result": "'Edited src/app.py'",
            "diffs": [{ "path": "src/app.py", "diff": "-10 x = 1\n+10 x = 2\n 11 y = 3\n    ..." }],
        }),
        false,
        false,
    )
}

fn trimmed_rows(lines: &[Line]) -> Vec<String> {
    lines
        .iter()
        .skip(1)
        .map(|line| text_of(line).trim_end().to_string())
        .collect()
}

#[test]
fn edit_diffs_collapse_to_a_file_summary_line_in_overview() {
    let card = edit_cell_card();
    let summary = vec!["    \u{25b8} src/app.py +1 -1".to_string()];
    let lines = render(
        &card,
        0,
        Detail::Overview,
        Detail::Overview,
        crate::tool_card::BlockLevels::at(Detail::Overview),
        &theme(),
        40,
        true,
    );
    assert_eq!(trimmed_rows(&lines), summary);
    // A click-expanded card keeps the conversation level's collapsed diff.
    let toggled = render(
        &card,
        0,
        Detail::All,
        Detail::Overview,
        crate::tool_card::BlockLevels::at(Detail::Overview),
        &theme(),
        40,
        true,
    );
    assert!(!trimmed_rows(&toggled)
        .iter()
        .any(|row| row.contains("10 + x = 2")));
}

#[test]
fn edit_diffs_expand_to_numbered_rows_in_details() {
    let card = edit_cell_card();
    let lines = render(
        &card,
        0,
        Detail::Details,
        Detail::Details,
        crate::tool_card::BlockLevels::at(Detail::Details),
        &theme(),
        40,
        true,
    );
    assert_eq!(
        trimmed_rows(&lines),
        vec![
            "    \u{25be} src/app.py +1 -1".to_string(),
            "  10 - x = 1".to_string(),
            "  10 + x = 2".to_string(),
            "  11   y = 3".to_string(),
            "       ...".to_string(),
        ]
    );
    // Full-width rows on the diff backgrounds.
    assert_eq!(text_of(&lines[2]).chars().count(), 40);
    assert_eq!(
        lines[3][1].style,
        theme()
            .fg_style(ThemeColor::ToolDiffAdded)
            .patch(theme().bg_style(crate::theme::ThemeBg::ToolDiffAddedBg))
    );
    assert_eq!(
        count(
            &card,
            0,
            Detail::Details,
            Detail::Details,
            crate::tool_card::BlockLevels::at(Detail::Details),
            &theme(),
            40,
            true
        ),
        lines.len()
    );
}

#[test]
fn an_aborted_cell_freezes_its_duration_from_card_timestamps() {
    let now = std::time::Instant::now();
    let mut card = cell_card("print('x')", Value::Null, true, false);
    card.started_at = now.checked_sub(std::time::Duration::from_secs(4));
    card.ended_at = now.checked_sub(std::time::Duration::from_secs(1));
    card.aborted = true;
    let first = render(
        &card,
        0,
        Detail::Overview,
        Detail::Overview,
        crate::tool_card::BlockLevels::at(Detail::Overview),
        &theme(),
        100,
        true,
    );
    let later = render(
        &card,
        10,
        Detail::Overview,
        Detail::Overview,
        crate::tool_card::BlockLevels::at(Detail::Overview),
        &theme(),
        100,
        true,
    );
    assert_eq!(
        first, later,
        "a settled timer never repaints a different duration"
    );
    assert!(text_of(&first[0]).contains("3.0s"), "got: {first:?}");
}

#[test]
fn the_summary_title_carries_the_cell_state_by_colour() {
    use crate::theme::ThemeColor::{Accent, BashMode, Error, Muted, Success};
    let theme = theme();
    let running = cell_card("print(1)", json!({}), false, true);
    let done = cell_card("print(1)", json!({ "status": "ok" }), false, false);
    let interrupted = ToolCallCard {
        aborted: true,
        ..running.clone()
    };
    // The marker and the language label (the title) of each summary line.
    let colours: Vec<_> = [&running, &done, &interrupted]
        .into_iter()
        .map(|card| {
            let line = &render_card(card, Detail::Overview)[0];
            (line[1].style.fg, line[3].style.fg)
        })
        .collect();
    let fg = |color| theme.fg_style(color).fg;
    assert_eq!(
        colours,
        vec![
            (fg(BashMode), fg(Accent)),
            (fg(Success), fg(Muted)),
            (fg(Error), fg(Error)),
        ]
    );
}

/// A Scheme kernel cell (`eval`) gets the kernel card with its own label and
/// its first form as the preview, and its code is highlighted as Scheme: the
/// Python reader would take `#t` for the start of a comment.
#[test]
fn a_scheme_cell_renders_on_the_kernel_card_as_scheme() {
    let card = ToolCallCard {
        name: "eval".into(),
        ..cell_card(
            "(define ok #t)\n(displayln ok)",
            json!({ "status": "ok", "durationMs": 2, "stdout": "#t\n" }),
            false,
            false,
        )
    };
    let rows = super::super::render_tool_card(
        &card,
        0,
        Detail::All,
        Detail::All,
        crate::tool_card::BlockLevels::at(Detail::All),
        &theme(),
        100,
        true,
    );
    let flat: Vec<String> = rows.iter().map(text_of).collect();
    // The first line's tokens, after the card's margin and gutter.
    let palette = highlight::SyntaxPalette::from_theme(&theme());
    let plain = ratatui::style::Style::default();
    let code_spans: Vec<(&str, ratatui::style::Style)> = rows[1][2..]
        .iter()
        .map(|span| (span.content.as_str(), span.style))
        .collect();
    assert_eq!(
        (
            flat[0].contains("\u{2713} scheme \u{00b7} (define ok #t) \u{00b7}"),
            flat[1].trim_end(),
            flat[2].trim_end(),
            code_spans,
        ),
        (
            true,
            " \u{2570}\u{2500} (define ok #t)",
            "    (displayln ok)",
            vec![
                ("(", plain),
                ("define", palette.keyword),
                (" ok ", plain),
                ("#t", palette.number),
                (")", plain),
            ]
        ),
        "{flat:?}"
    );
}

/// A Scheme cell that is mostly `bash` calls is titled `bash` from its code
/// alone: the title is the same while the cell waits, while it runs with no
/// result yet, and once it has settled, whatever the result says it ran.
#[test]
fn a_scheme_bash_cell_keeps_one_title_from_start_to_finish() {
    let code = "(bash \"cargo test -p pa-tui\")\n(bash \"git status\")";
    let titled = |details: Value, partial: bool| {
        let card = ToolCallCard {
            name: "eval".into(),
            ..cell_card(code, details, false, partial)
        };
        let row = text_of(&render_card(&card, Detail::Overview)[0]);
        row.split(" \u{00b7} ")
            .take(3)
            .map(str::to_string)
            .collect::<Vec<_>>()[0..3]
            .join(" | ")
            .trim_start_matches(|marker: char| !marker.is_alphabetic())
            .to_string()
    };
    let title = "bash | cargo test -p pa-tui | +1 more";
    assert_eq!(
        (
            titled(json!({}), true),
            titled(
                json!({ "status": "ok", "durationMs": 2, "stdout": "ok\n" }),
                false
            ),
            titled(
                json!({
                    "status": "ok",
                    "durationMs": 2,
                    "bashCommands": { "first": "something else", "count": 9, "lines": 9 },
                }),
                false,
            ),
        ),
        (title.to_string(), title.to_string(), title.to_string()),
    );
}

/// A `bash` call that asks to run elevated is badged on its card's title from
/// its code, while it waits for the user's consent and once it has settled;
/// a call whose options are not written out is badged from its result; any
/// other command is not badged.
#[test]
fn an_elevated_command_is_badged_on_its_title() {
    let titled = |code: &str, details: Value, partial: bool| {
        let card = ToolCallCard {
            name: "eval".into(),
            ..cell_card(code, details, false, partial)
        };
        let row = text_of(&render_card(&card, Detail::Overview)[0]);
        row.split(" \u{00b7} ")
            .next()
            .unwrap_or_default()
            .trim_start_matches(|marker: char| !marker.is_alphabetic())
            .to_string()
    };
    let badged = format!("bash {}", if cfg!(windows) { "admin" } else { "root" });
    let elevated = "(bash \"netsh advfirewall reset\" elevated: #t)";
    // The spelling a saved session's cell from before `name:` keywords has.
    let saved = "(bash \"netsh advfirewall reset\" #:elevated #t)";
    // The options hash a saved session's cell (or a deprecated call) passes.
    let hashed = "(bash \"netsh advfirewall reset\" (hash 'elevated #t))";
    let settled = json!({
        "status": "ok",
        "durationMs": 2,
        "bashCommands": { "first": "apt-get update", "count": 1, "lines": 1, "elevated": true },
    });
    assert_eq!(
        [
            titled(elevated, json!({}), true),
            titled(saved, json!({}), true),
            titled(hashed, json!({}), true),
            titled(elevated, settled.clone(), false),
            titled("(bash \"apt-get update\" options)", settled, false),
            titled("(bash \"ls\" elevated: #f background: #t)", json!({}), true),
            titled(
                "(bash \"ls\" (hash 'elevated #f 'background #t))",
                json!({}),
                true
            ),
        ],
        [
            badged.clone(),
            badged.clone(),
            badged.clone(),
            badged.clone(),
            badged,
            "bash".to_string(),
            "bash".to_string()
        ]
    );
}

/// A cell's MCP text result is one collapsed header in overview and, expanded, the text
/// rendered as Markdown under it: the heading and list markers are rendered, not shown raw.
#[test]
fn an_mcp_text_result_folds_to_its_header_and_opens_as_markdown() {
    let card = cell_card(
        "(mcp-call \"files\" \"notes\")",
        json!({
            "status": "ok",
            "durationMs": 5,
            "result": "\"# Notes\"",
            "mcpTexts": [{ "server": "files", "tool": "notes", "text": "# Notes\n\n- first\n- second" }],
        }),
        false,
        false,
    );
    let at = |level: Detail| {
        trimmed_rows(&render(
            &card,
            0,
            Detail::Overview,
            Detail::Overview,
            crate::tool_card::BlockLevels::at(level),
            &theme(),
            40,
            true,
        ))
    };
    assert_eq!(
        (at(Detail::Overview), at(Detail::Details)),
        (
            vec![" \u{25b8} files \u{b7} notes \u{b7} 4 lines".to_string()],
            [
                " \u{25be} files \u{b7} notes \u{b7} 4 lines",
                "   Notes",
                "",
                "   - first",
                "   - second",
            ]
            .map(str::to_string)
            .to_vec(),
        )
    );
}

/// Each fan-out a cell ran is a row on its card, collapsed too: its tasks' statuses and the
/// longest one's time; expanded, a row per task follows, and the tasks the kernel did not
/// list are counted.
#[test]
fn fan_outs_render_a_row_each_and_their_tasks_when_expanded() {
    let task = |status: &str, ms: u64| json!({ "status": status, "durationMs": ms });
    let card = cell_card(
        "(par-map web-read urls)",
        json!({ "status": "ok", "durationMs": 40, "fanOuts": [
            { "kind": "par-map", "count": 3, "tasks": [task("ok", 1200), task("error", 30), task("stopped", 0)] },
            { "kind": "map", "count": 70, "tasks": [task("ok", 5)] },
        ] }),
        false,
        false,
    );
    let rows = |detail: Detail| -> Vec<String> {
        render(
            &card,
            0,
            detail,
            detail,
            crate::tool_card::BlockLevels::at(detail),
            &theme(),
            100,
            true,
        )
        .iter()
        .map(text_of)
        .filter(|row| {
            row.starts_with(" \u{21c9}")
                || row.starts_with("   #")
                || row.starts_with("   \u{2026}")
        })
        .collect()
    };
    assert_eq!(
        (rows(Detail::Overview), rows(Detail::All)),
        (
            vec![
                " \u{21c9} par-map \u{b7} 3 tasks \u{b7} 1 ok, 1 error, 1 stopped \u{b7} longest 1.2s".to_string(),
                " \u{21c9} map \u{b7} 70 tasks \u{b7} 1 ok \u{b7} longest 5ms".to_string(),
            ],
            vec![
                " \u{21c9} par-map \u{b7} 3 tasks \u{b7} 1 ok, 1 error, 1 stopped \u{b7} longest 1.2s".to_string(),
                "   #1 ok 1.2s".to_string(),
                "   #2 error 30ms".to_string(),
                "   #3 stopped 0ms".to_string(),
                " \u{21c9} map \u{b7} 70 tasks \u{b7} 1 ok \u{b7} longest 5ms".to_string(),
                "   #1 ok 5ms".to_string(),
                "   \u{2026} 69 more".to_string(),
            ],
        )
    );
}
