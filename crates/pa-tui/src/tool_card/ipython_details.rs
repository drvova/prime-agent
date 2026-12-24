//! Parsing of ipython execution `details` for the cell card: the
//! details record, the background-shell handle repr, literal shell
//! launches, the transcript reads, and the edit-confirmation and
//! agent-message-receipt suppressions.

use serde_json::Value;

/// Parsed `details` of one ipython execution result.
pub(crate) struct IpythonDetails {
    pub(crate) duration_ms: Option<f64>,
    pub(crate) status: Option<String>,
    pub(crate) error_ename: Option<String>,
    pub(crate) stdout: Option<String>,
    pub(crate) stderr: Option<String>,
    pub(crate) result: Option<String>,
    pub(crate) background_output: Option<String>,
    pub(crate) error: Option<IpythonError>,
    pub(crate) diffs: Vec<Value>,
    pub(crate) sent_agent_messages: Vec<Value>,
    pub(crate) bash_commands: Option<BashCommands>,
    pub(crate) transcript_reads: Vec<TranscriptRead>,
    /// The todo list the cell's last `todo.set`/`todo.update` left (`todoList`).
    pub(crate) todo_list: Option<pa_types::todo::TodoList>,
    /// The cell's settled `ask(...)` questions, in order (`questions`).
    pub(crate) questions: Vec<AskedQuestion>,
    /// The cell's MCP calls that answered with plain text, in order (`mcpTexts`): rendered as
    /// Markdown under the cell.
    pub(crate) mcp_texts: Vec<McpText>,
    /// The fan-outs the cell ran (`par-map`, `par`, a `map` the kernel overlapped), in order
    /// (`fanOuts`): a row each, and a row per task when the card is expanded.
    pub(crate) fan_outs: Vec<FanOut>,
    /// The newest output of the command a running cell is waiting for
    /// (`runningCommand.output`), empty while it has printed nothing.
    pub(crate) running_command: Option<String>,
}

/// One fan-out a cell ran: what ran it (`par-map`, `par`, `map`), how many tasks it had, and
/// the first of them (the kernel keeps 64) in order.
#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize)]
pub(crate) struct FanOut {
    pub(crate) kind: String,
    pub(crate) count: u64,
    pub(crate) tasks: Vec<FanOutTask>,
}

/// One task of a fan-out: `ok`, `error`, or `stopped` (a failure before it stopped it), and
/// its time.
#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct FanOutTask {
    pub(crate) status: String,
    pub(crate) duration_ms: u64,
}

/// A fan-out's card row: `3 tasks · 2 ok, 1 error · longest 1.2s` (the statuses that
/// occurred, in the order ok, error, stopped; the longest only once a task took time).
pub(crate) fn fan_out_summary(fan_out: &FanOut) -> String {
    let tasks = format!(
        "{} task{}",
        fan_out.count,
        if fan_out.count == 1 { "" } else { "s" }
    );
    let statuses: Vec<String> = ["ok", "error", "stopped"]
        .iter()
        .filter_map(|status| {
            let count = fan_out
                .tasks
                .iter()
                .filter(|task| task.status == *status)
                .count();
            (count > 0).then(|| format!("{count} {status}"))
        })
        .collect();
    let longest = fan_out
        .tasks
        .iter()
        .map(|task| task.duration_ms)
        .max()
        .filter(|longest| *longest > 0)
        .map(|longest| format!(" \u{b7} longest {}", format_duration(longest as f64)));
    format!(
        "{tasks} \u{b7} {}{}",
        statuses.join(", "),
        longest.unwrap_or_default()
    )
}

/// One MCP tool call that answered with plain text (not JSON).
#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize)]
pub(crate) struct McpText {
    pub(crate) server: String,
    pub(crate) tool: String,
    pub(crate) text: String,
    /// The kernel cut the text to its card limit.
    #[serde(default)]
    pub(crate) truncated: bool,
}

/// One settled `ask(...)` question the cell card records: what was asked, how it settled
/// (`answered`, `declined`, `timed_out`, `no_user`, `cancelled`, `interrupted`), and the answer;
/// a form of several questions lists each with its answer (`items`).
#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize)]
pub(crate) struct AskedQuestion {
    pub(crate) text: String,
    pub(crate) status: String,
    #[serde(default)]
    pub(crate) answer: Vec<String>,
    #[serde(default)]
    pub(crate) items: Vec<AskedItem>,
}

/// One question of a settled form and its answer (empty when none was given).
#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize)]
pub(crate) struct AskedItem {
    pub(crate) text: String,
    #[serde(default)]
    pub(crate) answer: Vec<String>,
}

pub(crate) struct IpythonError {
    pub(crate) ename: String,
    pub(crate) evalue: String,
    pub(crate) traceback: Vec<String>,
}

/// The `bashCommands` details field: the first executed `bash()` command,
/// how many ran, and their summed non-blank line count.
#[derive(Clone)]
pub(crate) struct BashCommands {
    pub(crate) first: String,
    pub(crate) count: usize,
    pub(crate) lines: usize,
    /// Whether any of them ran elevated (`elevated`, absent when none did).
    pub(crate) elevated: bool,
}

fn read_bash_commands(value: &Value) -> Option<BashCommands> {
    let record = value.as_object()?;
    Some(BashCommands {
        first: record.get("first")?.as_str()?.to_string(),
        count: record
            .get("count")?
            .as_u64()
            .and_then(|count| usize::try_from(count).ok())?,
        lines: record
            .get("lines")?
            .as_u64()
            .and_then(|lines| usize::try_from(lines).ok())?,
        elevated: record.get("elevated").and_then(Value::as_bool) == Some(true),
    })
}

/// One `transcriptReads` record: what one `rlm.session.messages` read returned.
pub(crate) struct TranscriptRead {
    returned: u64,
    first: Option<u64>,
    total: u64,
    roles: Vec<String>,
    /// The family member whose transcript was read; `None` for the session's own.
    agent: Option<String>,
}

impl TranscriptRead {
    fn parse(value: &Value) -> Option<TranscriptRead> {
        Some(TranscriptRead {
            returned: value.get("returned")?.as_u64()?,
            first: value.get("first").and_then(Value::as_u64),
            total: value.get("total")?.as_u64()?,
            roles: value
                .get("roles")?
                .as_array()?
                .iter()
                .filter_map(Value::as_str)
                .map(str::to_string)
                .collect(),
            agent: value
                .get("agent")
                .and_then(Value::as_str)
                .map(str::to_string),
        })
    }
}

/// The card row for a cell's reads: `read 5 messages (role user) #12–#16 of 17`
/// for one read, `read 13 messages in 3 reads` for several. Reads of one family
/// member's transcript name it: `read 10 messages from worker-a #0–#9 of 40`.
pub(crate) fn transcript_reads_summary(reads: &[TranscriptRead]) -> Option<String> {
    let plural =
        |count: u64, noun: &str| format!("{count} {noun}{}", if count == 1 { "" } else { "s" });
    let agent = reads.first()?.agent.as_deref();
    let from = agent
        .filter(|_| reads.iter().all(|read| read.agent.as_deref() == agent))
        .map_or_default(|agent| format!(" from {agent}"));
    match reads {
        [read] => {
            let roles = (read.roles != ["*"]).then(|| format!(" (role {})", read.roles.join("|")));
            let range = read.first.filter(|_| read.returned > 0).map(|first| {
                let last = first + read.returned - 1;
                if first == last {
                    format!(" #{first}")
                } else {
                    format!(" #{first}\u{2013}#{last}")
                }
            });
            Some(format!(
                "read {}{from}{}{} of {}",
                plural(read.returned, "message"),
                roles.unwrap_or_default(),
                range.unwrap_or_default(),
                read.total
            ))
        }
        _ => Some(format!(
            "read {}{from} in {}",
            plural(reads.iter().map(|read| read.returned).sum(), "message"),
            plural(reads.len() as u64, "read")
        )),
    }
}

/// The card row for the list a cell's todo calls left: `2/5 · <current item>`, `2/5 · next:
/// <first pending>` between items, `5/5 · all done` once finished.
pub(crate) fn todo_list_summary(list: &pa_types::todo::TodoList) -> Option<String> {
    use pa_types::todo::TodoStatus;
    if list.items.is_empty() {
        return Some("cleared".to_string());
    }
    let progress = list.progress();
    let tail = match list.active() {
        Some(active) => active.text.clone(),
        None => match list
            .items
            .iter()
            .find(|item| item.status == TodoStatus::Pending)
        {
            Some(next) => format!("next: {}", next.text),
            None => "all done".to_string(),
        },
    };
    Some(format!("{progress} \u{b7} {tail}"))
}

pub(crate) fn read_error_details(value: &Value) -> Option<IpythonError> {
    let record = value.as_object()?;
    let ename = record.get("ename")?.as_str()?.to_string();
    Some(IpythonError {
        ename,
        evalue: record
            .get("evalue")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string(),
        traceback: record
            .get("traceback")
            .and_then(Value::as_array)
            .map_or_default(|rows| {
                rows.iter()
                    .filter_map(Value::as_str)
                    .map(str::to_string)
                    .collect()
            }),
    })
}

impl IpythonDetails {
    /// What the card shows for the cell's value: `None` when it is blank or
    /// a row above already says it (the diff of an edit, the receipt of a
    /// sent message). A Scheme cell's value is printed as data, so a kernel
    /// function's reply arrives as a printed hash: its readable field (a
    /// command's `output`, a file view's `text`) is shown in its place when
    /// it has any, and any other value as it was printed.
    pub(crate) fn shown_result(
        &self,
        language: Option<pa_types::ai::KernelLanguage>,
    ) -> Option<std::borrow::Cow<'_, str>> {
        use std::borrow::Cow;
        let result = self.result.as_deref().filter(|s| !s.trim().is_empty())?;
        let hash = match language {
            Some(pa_types::ai::KernelLanguage::Scheme) => {
                super::scheme_value::PrintedHash::parse(result)
            }
            Some(pa_types::ai::KernelLanguage::Python) | None => {
                let said = is_edit_confirmation(Some(result), &self.diffs)
                    || is_agent_message_receipt(Some(result), &self.sent_agent_messages);
                return (!said).then_some(Cow::Borrowed(result));
            }
        };
        let Some(hash) = hash else {
            return Some(Cow::Borrowed(result));
        };
        let text = hash.string("text");
        let edited = !self.diffs.is_empty()
            && text
                .as_deref()
                .is_some_and(|text| text.starts_with("Edited "));
        let receipt = hash.string("id").is_some_and(|id| {
            self.sent_agent_messages
                .iter()
                .any(|sent| sent.get("id").and_then(Value::as_str) == Some(id.as_str()))
        });
        if edited || receipt {
            return None;
        }
        let readable = |text: Option<String>| text.filter(|text| !text.trim().is_empty());
        match hash.bash_outcome() {
            // The title says how the command exited: an empty output is no output.
            Some(_) => readable(hash.string("output")).map(Cow::Owned),
            // A blank `text` is not all the reply said (a waited cell's
            // status, a file's path): the model read the printed hash, so
            // the card shows it.
            None => Some(readable(text).map_or(Cow::Borrowed(result), Cow::Owned)),
        }
    }

    pub(crate) fn parse(details: &Value) -> IpythonDetails {
        let empty = IpythonDetails {
            duration_ms: None,
            status: None,
            error_ename: None,
            stdout: None,
            stderr: None,
            result: None,
            background_output: None,
            error: None,
            diffs: Vec::new(),
            sent_agent_messages: Vec::new(),
            bash_commands: None,
            transcript_reads: Vec::new(),
            todo_list: None,
            questions: Vec::new(),
            mcp_texts: Vec::new(),
            fan_outs: Vec::new(),
            running_command: None,
        };
        let Some(record) = details.as_object() else {
            return empty;
        };
        let error = record.get("error").and_then(read_error_details);
        IpythonDetails {
            duration_ms: record.get("durationMs").and_then(Value::as_f64),
            status: record
                .get("status")
                .and_then(Value::as_str)
                .map(str::to_string),
            error_ename: error.as_ref().map(|e| e.ename.clone()).or_else(|| {
                record
                    .get("errorEname")
                    .and_then(Value::as_str)
                    .map(str::to_string)
            }),
            stdout: record
                .get("stdout")
                .and_then(Value::as_str)
                .map(str::to_string),
            stderr: record
                .get("stderr")
                .and_then(Value::as_str)
                .map(str::to_string),
            result: record
                .get("result")
                .and_then(Value::as_str)
                .map(str::to_string),
            background_output: record
                .get("backgroundOutput")
                .and_then(Value::as_str)
                .map(str::to_string),
            error,
            diffs: record
                .get("diffs")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default(),
            sent_agent_messages: record
                .get("sentAgentMessages")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default(),
            bash_commands: record.get("bashCommands").and_then(read_bash_commands),
            running_command: record
                .get("runningCommand")
                .and_then(|running| running.get("output"))
                .and_then(Value::as_str)
                .map(str::to_string),
            transcript_reads: record
                .get("transcriptReads")
                .and_then(Value::as_array)
                .map_or_default(|reads| reads.iter().filter_map(TranscriptRead::parse).collect()),
            todo_list: record
                .get("todoList")
                .and_then(|list| serde_json::from_value(list.clone()).ok()),
            questions: record
                .get("questions")
                .and_then(Value::as_array)
                .map_or_default(|questions| {
                    questions
                        .iter()
                        .filter_map(|question| serde_json::from_value(question.clone()).ok())
                        .collect()
                }),
            fan_outs: record
                .get("fanOuts")
                .and_then(Value::as_array)
                .map_or_default(|fan_outs| {
                    fan_outs
                        .iter()
                        .filter_map(|fan_out| serde_json::from_value(fan_out.clone()).ok())
                        .collect()
                }),
            mcp_texts: record
                .get("mcpTexts")
                .and_then(Value::as_array)
                .map_or_default(|texts| {
                    texts
                        .iter()
                        .filter_map(|text| serde_json::from_value(text.clone()).ok())
                        .collect()
                }),
        }
    }
}

/// `formatDuration`: whole `ms` below a second, tenths above.
pub(crate) fn format_duration(duration_ms: f64) -> String {
    if duration_ms < 1000.0 {
        format!("{}ms", duration_ms.round())
    } else {
        format!("{:.1}s", duration_ms / 1000.0)
    }
}

/// Strip one layer of repr quotes so an `execute_result` string compares
/// cleanly (TS `stripReprQuotes`).
pub(crate) fn strip_repr_quotes(text: &str) -> &str {
    let trimmed = text.trim();
    if trimmed.len() >= 2
        && ((trimmed.starts_with('\'') && trimmed.ends_with('\''))
            || (trimmed.starts_with('"') && trimmed.ends_with('"')))
    {
        &trimmed[1..trimmed.len() - 1]
    } else {
        trimmed
    }
}

/// True when `text` is the edit skill's "Edited <path>" confirmation for one
/// of the cell's diffs (TS `isEditConfirmation`).
pub(crate) fn is_edit_confirmation(text: Option<&str>, diffs: &[Value]) -> bool {
    let Some(text) = text else {
        return false;
    };
    let stripped = strip_repr_quotes(text);
    diffs.iter().any(|diff| {
        diff.get("path")
            .and_then(Value::as_str)
            .is_some_and(|path| stripped == format!("Edited {path}"))
    })
}

/// One parsed sent agent message (TS `SentAgentMessageDisplay`): the
/// body text, `delivered` vs `queued`, and the counterpart's display
/// name (name, then active session id, session id, then `unknown`; the
/// viewer-relative arrow is the operator's 2026-09-25 directive).
pub(crate) struct SentAgentMessage {
    pub(crate) message: String,
    pub(crate) delivered: bool,
    pub(crate) counterpart: String,
}

/// Parse one `sentAgentMessages` entry; `None` on a malformed record
/// (a missing message or target leaves nothing renderable).
pub(crate) fn parse_sent_agent_message(value: &Value) -> Option<SentAgentMessage> {
    let message = value.get("message")?.as_str()?.to_string();
    let delivered = value.get("deliveryStatus").and_then(Value::as_str) == Some("delivered");
    let target = value.get("target").unwrap_or(&Value::Null);
    let counterpart = ["sessionName", "activeSessionId", "sessionId"]
        .iter()
        .find_map(|key| {
            target
                .get(*key)
                .and_then(Value::as_str)
                .map(str::to_string)
                .filter(|name| !name.trim().is_empty())
        })
        .unwrap_or_else(|| "unknown".to_string());
    Some(SentAgentMessage {
        message,
        delivered,
        counterpart,
    })
}

/// True when `text` is the `agent_message.send` receipt dict for one of
/// the sent messages already summarized above the output.
pub(crate) fn is_agent_message_receipt(text: Option<&str>, messages: &[Value]) -> bool {
    let Some(text) = text else {
        return false;
    };
    if messages.is_empty() {
        return false;
    }
    let stripped = strip_repr_quotes(text);
    messages.iter().any(|message| {
        let Some(id) = message.get("id").and_then(Value::as_str) else {
            return false;
        };
        stripped.starts_with(&format!("{{'id': '{id}"))
            || stripped.starts_with(&format!("{{\"id\": \"{id}"))
    })
}

/// A background shell launched by the cell (TS `readBackgroundShellHandle`:
/// the result is a `<BashHandle pid=... running|exit_code=N command=...>`
/// repr).
pub(crate) struct BackgroundShell {
    pub(crate) exit_code: Option<i64>,
}

/// TS `readLiteralShellLaunch`: the cell is a single `bash('...')` call
/// (optionally assigned, optionally preceded by the rlm import).
pub(crate) fn literal_shell_command(code: &str) -> Option<String> {
    let launch: Vec<&str> = code
        .trim()
        .lines()
        .filter(|line| {
            !line.trim().is_empty() && !line.trim_start().starts_with("from rlm import bash")
        })
        .filter(|line| line.trim() != "import rlm")
        .collect();
    let source = launch.first()?.trim_end();
    let open = source.find('(')?;
    if !source.ends_with(')') {
        return None;
    }
    let head = &source[..open];
    let call = head.trim_end();
    // `(?:([A-Za-z_]\w*)\s*=\s*)?(?:rlm\.)?bash`
    let call_name = call.strip_suffix("bash")?;
    let call_name = call_name.strip_suffix(".rlm").unwrap_or(call_name);
    if !call_name.is_empty() {
        let trimmed = call_name.trim();
        let var = trimmed.strip_suffix('=').map(str::trim_end)?;
        if var.is_empty()
            || !var
                .chars()
                .next()
                .is_some_and(|c| c == '_' || c.is_ascii_alphabetic())
            || !var.chars().all(|c| c == '_' || c.is_ascii_alphanumeric())
        {
            return None;
        }
    }
    read_python_string(source[open + 1..source.len() - 1].trim())
}

/// A single-quoted or double-quoted python string literal body (TS
/// `readPythonString`).
pub(crate) fn read_python_string(text: &str) -> Option<String> {
    let mut chars = text.chars();
    let quote = chars.next()?;
    if quote != '\'' && quote != '"' {
        return None;
    }
    let mut out = String::new();
    while let Some(c) = chars.next() {
        if c == '\\' {
            out.push(chars.next()?);
            continue;
        }
        if c == quote {
            return Some(out);
        }
        out.push(c);
    }
    None
}

pub(crate) fn read_background_shell(code: &str, details: &Value) -> Option<BackgroundShell> {
    let result = details.get("result")?.as_str()?;
    let trimmed = result.trim();
    let rest = trimmed.strip_prefix("<BashHandle pid=")?;
    let (pid, rest) = rest.split_once(' ')?;
    if pid.parse::<u64>().ok()? == 0 {
        return None;
    }
    let (state, rest) = rest.split_once(' ')?;
    let exit_code = if state == "running" {
        None
    } else {
        let code = state.strip_prefix("exit_code=")?.parse::<i64>().ok()?;
        Some(code)
    };
    if !rest.starts_with("command=") || !rest.ends_with('>') {
        return None;
    }
    let command = read_python_string(&rest["command=".len()..rest.len() - 1])?;
    if literal_shell_command(code).as_deref() != Some(command.as_str()) {
        return None;
    }
    Some(BackgroundShell { exit_code })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_sent_agent_message_shapes() {
        let delivered = parse_sent_agent_message(&serde_json::json!({
            "id": "agentmsg_1",
            "message": "Ping.",
            "deliveryStatus": "delivered",
            "receiverRole": "parent",
            "target": { "activeSessionId": "a1", "sessionId": "s1", "sessionName": "Worker" },
        }))
        .expect("delivered receipt");
        assert!(delivered.delivered);
        assert_eq!(delivered.message, "Ping.");
        assert_eq!(delivered.counterpart, "Worker");
        let by_active = parse_sent_agent_message(&serde_json::json!({
            "id": "agentmsg_2",
            "message": "Ping.",
            "deliveryStatus": "queued",
            "receiverRole": "sibling",
            "target": { "activeSessionId": "a1", "sessionId": "s1" },
        }))
        .expect("queued receipt");
        assert!(!by_active.delivered);
        assert_eq!(by_active.counterpart, "a1");
        let by_session = parse_sent_agent_message(&serde_json::json!({
            "id": "agentmsg_3",
            "message": "Ping.",
            "deliveryStatus": "queued",
            "target": { "sessionId": "s1" },
        }))
        .expect("bare target");
        assert_eq!(by_session.counterpart, "s1");
        let unknown = parse_sent_agent_message(&serde_json::json!({
            "id": "agentmsg_4",
            "message": "Ping.",
            "deliveryStatus": "queued",
        }))
        .expect("missing target falls back to unknown");
        assert_eq!(unknown.counterpart, "unknown");
        assert!(parse_sent_agent_message(&serde_json::json!({
            "id": "agentmsg_5",
            "deliveryStatus": "delivered",
        }))
        .is_none());
    }
}
