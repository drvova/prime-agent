//! Records what this crate answers into `odin/sources/testdata/golden.json`,
//! the reference the Odin port is tested against:
//! `cargo run -p pa-sources --example record_golden`.

use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use globset::GlobBuilder;
use hmac::{Hmac, Mac};
use pa_sources::schedule::{parse_duration, parse_instant, Cron, DurationUnits, Schedule};
use pa_sources::{Publisher, PublisherClosed, SourceKind, StartContext};
use pa_types::event_log::NewEvent;
use serde_json::{json, Value};
use sha2::Sha256;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

const GOLDEN: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../odin/sources/testdata/golden.json"
);

/// 2023-11-14T22:13:20Z between minutes, 2026-11-25T09:30:00Z on one,
/// 2024-02-28T23:59:30.500Z before a leap day, and the last millisecond of
/// 2026: the clocks pa-core pins its schedules on.
const CLOCKS: [u64; 4] = [
    1_700_000_000_000,
    1_795_599_000_000,
    1_709_164_770_500,
    1_798_761_599_999,
];
const DAY_MS: u64 = 86_400_000;

const DURATIONS: &[&str] = &[
    "30s",
    "10m",
    "1h30m",
    "2 hours",
    "1h 30m",
    "  5 min ",
    "1 hour 30 minutes",
    "30 sec",
    "2d",
    "1day2hrs3mins4seconds",
    "0m",
    "00012m",
    "1m1m",
    "",
    "   ",
    "10",
    "5x",
    "m",
    "1H",
    "10m5",
    "99999999999999999999d",
    "18446744073709551615s",
    "213503982334d",
    "213503982335d",
    "-5m",
    "+5m",
    "1.5h",
    "5\u{a0}m",
    "5\tm",
    "٣m",
    "1_0m",
    "1 h , 2 m",
    "1week",
];

const INSTANTS: &[&str] = &[
    "2026-11-25T09:30:00Z",
    "2026-11-25t09:30:00z",
    " 2026-11-25T09:30:00Z ",
    "2026-11-25T10:30:00.250+01:00",
    "2026-11-25T04:30-05",
    "2026-11-25T09:30",
    "2026-11-25T09",
    "2026-1-5T3:4:5",
    "2026-11-25T09:30:00.1Z",
    "2026-11-25T09:30:00.123456Z",
    "2026-11-25T09:30:00.Z",
    "2026-11-25T09:30:00.1xZ",
    "2024-02-29T23:59:59.999Z",
    "2000-02-29T00:00:00Z",
    "2100-02-29T00:00:00Z",
    "2026-02-29T00:00:00Z",
    "2026-04-31T00:00:00Z",
    "2026-13-01T00:00:00Z",
    "2026-00-01T00:00:00Z",
    "2026-01-00T00:00:00Z",
    "2026-01-32T00:00:00Z",
    "1970-01-01T00:00:00Z",
    "1970-01-01T00:00:00+00:01",
    "1970-01-01T00:00:00-00:01",
    "1969-12-31T23:59:59Z",
    "2026-11-25 09:30:00",
    "2026-11-25T09:30:00+0100",
    "2026-11-25T09:30:00+24",
    "2026-11-25T09:30:00+23:59",
    "2026-11-25T09:30:00+01:60",
    "2026-11-25T09:30:00+01:00:00",
    "2026-11-25T24:00:00Z",
    "2026-11-25T09:60:00Z",
    "2026-11-25T09:30:60Z",
    "2026-11-25T09:30:00:00Z",
    "2026-11-25T",
    "2026-11-25T-05",
    "2026-11-25",
    "2026-11-25-01T00:00Z",
    "2026-11T00:00Z",
    "2026-11-25T09:30:00 Z",
    "9999-12-31T23:59:59.999Z",
    "",
    "T",
    "tomorrow",
];

const CRONS: &[&str] = &[
    "@hourly",
    "@daily",
    "@midnight",
    "@weekly",
    "@monthly",
    "@yearly",
    "@annually",
    " @hourly ",
    "@Hourly",
    "@reboot",
    "0 12 * * *",
    "*/15 9-17 * * 1-5",
    "*/15 9-10 * * 1-5",
    "0 0 * * 7",
    "0 0 * * 0",
    "0 0 * * 1-7",
    "0 0 * * 5-7",
    "0 0 * * */2",
    "0 0 13 * 5",
    "0 0 31 * *",
    "30 2 1,15 * *",
    "5-10/2 * * * *",
    "7/3 * * * *",
    "1,1,2 * * * *",
    "59 23 31 12 *",
    "0 0 29 2 *",
    "0 0 29 2 1",
    "*/59 */23 */31 */12 *",
    "  0\t0  1 1 *  ",
    "0\u{a0}0 1 1 *",
    "0 0 30 2 *",
    "0 0 31 4,6,9,11 *",
    "*/60 * * * *",
    "* * * *",
    "* * * * * *",
    "60 * * * *",
    "* 24 * * *",
    "* * 0 * *",
    "* * 32 * *",
    "* * * 0 *",
    "* * * 13 *",
    "* * * * 8",
    "a * * * *",
    "*/0 * * * *",
    "*/ * * * *",
    "/5 * * * *",
    "5- * * * *",
    "-5 * * * *",
    "10-5 * * * *",
    "1-2-3 * * * *",
    "1/2/3 * * * *",
    "1, * * * *",
    ", * * * *",
    "+1 * * * *",
    "0 0 * JAN *",
    "99999999999999999999 * * * *",
    "\"* * * *",
    "é * * * *",
    "",
];

/// Sentences for `Schedule::parse`, beyond the crons above.
const SENTENCES: &[&str] = &[
    "in 10m",
    "IN 2H",
    "'In 2 Hours'",
    "in 3days",
    "in 0m",
    "in 30s",
    "in 10",
    "in ",
    "in",
    "in 213503982334d",
    "every 10s",
    "each 30s",
    "\"every 15 m\"",
    "Every 5 Minutes",
    "every 1d",
    "every 9s",
    "every 5s",
    "every 5",
    "every",
    "EACH 1H30M",
    "at 2100-01-01T00:00:00Z",
    "AT 2100-01-01T00:00:00Z",
    "at 2027-03-01T10:30:00.250+01:00",
    "at 2026-11-25T09:30:00Z",
    "at 1999-01-01T00:00:00Z",
    "at tomorrow",
    "at \"noon\"",
    "@hourly",
    "'@daily'",
    " \" 0 12 * * * \" ",
    "\"'in 10m'\"",
    "'in 10m\"",
    "tomorrow",
    "say \"hi\"\n\\now",
    "''",
    "'",
    "\"",
    "",
    "   ",
];

/// Characters that meet each other in every kind of glob token.
const GLOB_LETTERS: &[&str] = &[
    "a", "b", ".", "/", "*", "**", "**/", "/**", "?", "[ab]", "[!a]", "[a-c]", "{", ",", "}", "\\",
    "-", "[", "]", "é",
];
const GLOBS: &[&str] = &[
    "*.md",
    "notes/**/*.md",
    "**/*.md",
    "**",
    "**/",
    "/**",
    "a/**",
    "a/**/b",
    "**/b",
    "**/**/b",
    "a/**/**/b",
    "*",
    "?",
    "??",
    "a?b",
    "[ab]",
    "[!ab]",
    "[^ab]",
    "[]]",
    "[!]]",
    "[]-a]",
    "[a-]",
    "[-a]",
    "[a-c-e]",
    "[c-a]",
    "[a",
    "[",
    "a]",
    "[/]",
    "a[!b]c",
    "{a,b}",
    "{a,b}.md",
    "{a,{b,c}}",
    "{a,}",
    "{,a}b",
    "{}",
    "{",
    "}",
    "{a",
    "a}",
    "a,b",
    "{a/**,b}",
    "{**/a,b}",
    "{a,b/**}",
    "x{a,**}",
    "\\*",
    "\\a",
    "\\",
    "a\\",
    "\\[a]",
    "a**b",
    "a**/b",
    "a/**b",
    "***",
    "a/***/b",
    "é",
    "[é]",
    "?[à-ü].md",
    "?.md",
    "*.{md,txt}",
    ".*",
    "*.",
    "A",
    "",
    "/",
    "a//b",
    "//",
    "a/",
    "/a",
    "[[:alpha:]]",
    "(a)",
    "a+",
    "a|b",
    "^a$",
    "a.b",
    "[a.]",
    "[\\]",
    "[!a-c].md",
];
const GLOB_PATHS: &[&str] = &[
    "",
    "a",
    "b",
    "c",
    "A",
    "ab",
    "ba",
    "aab",
    "abc",
    "axb",
    "a.b",
    "a.md",
    "b.md",
    "d.md",
    ".md",
    "é.md",
    "x.txt",
    "README.md",
    ".a",
    "a.",
    "a/b",
    "a/b.md",
    "a/x/b",
    "a/x/y/b",
    "a//b",
    "/",
    "/a",
    "a/",
    "b/a",
    "x/a",
    "x/b",
    "b/x/y",
    "notes/a.md",
    "notes/x/y.md",
    "notes",
    "other/a.md",
    "é",
    "*",
    "[",
    "]",
    "[a]",
    "-",
    ",",
    "{",
    "}",
    "{a",
    "\\",
    "a,b",
    "a-b",
    "a\nb",
    "(a)",
    "a+",
    "aa",
    "a|b",
    "^a$",
    "xa",
    "x",
    "a/b/c",
    "ab/b",
];

fn glob(pattern: &str) -> Value {
    let built = GlobBuilder::new(pattern).literal_separator(true).build();
    match built {
        Err(error) => json!({"pattern": pattern, "error": error.to_string()}),
        Ok(glob) => {
            let matcher = glob.compile_matcher();
            let indexes: Vec<usize> = GLOB_PATHS
                .iter()
                .enumerate()
                .filter(|(_, path)| matcher.is_match(Path::new(path)))
                .map(|(index, _)| index)
                .collect();
            json!({"pattern": pattern, "matches": indexes})
        }
    }
}

/// The listed patterns, then 400 more put together at random (a fixed seed).
fn globs() -> Value {
    let mut state: u64 = 0x2545_f491_4f6c_dd1d;
    let mut below = |bound: usize| {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        usize::try_from(state % bound as u64).unwrap()
    };
    let mut cases: Vec<Value> = GLOBS.iter().map(|pattern| glob(pattern)).collect();
    for _ in 0..400 {
        let pattern: String = (0..2 + below(6))
            .map(|_| GLOB_LETTERS[below(GLOB_LETTERS.len())])
            .collect();
        cases.push(glob(&pattern));
    }
    cases.into()
}

fn schedule(schedule: &Schedule) -> Value {
    match schedule {
        Schedule::Every { interval_ms } => json!({"every": interval_ms}),
        Schedule::At { unix_ms } => json!({"at": unix_ms}),
        Schedule::Cron(cron) => json!({"cron": cron.expression()}),
    }
}

fn cron(text: &str) -> Value {
    match Cron::parse(text) {
        Err(error) => json!({"text": text, "error": error.to_string()}),
        Ok(cron) => {
            let expression = cron.expression().to_string();
            let schedule = Schedule::Cron(cron);
            let runs: Vec<Value> = CLOCKS
                .iter()
                .map(|now| {
                    let first = schedule.next_after(*now).unwrap();
                    let second = schedule.next_after(first).unwrap();
                    json!({
                        "next": [first, second, schedule.next_after(second)],
                        "latestDue": schedule.latest_due(first, first + 400 * DAY_MS + 1),
                    })
                })
                .collect();
            json!({"text": text, "expression": expression, "runs": runs})
        }
    }
}

fn sentence(text: &str) -> Value {
    let answers: Vec<Value> = CLOCKS[..2]
        .iter()
        .map(
            |now| match Schedule::parse(text, *now, Duration::from_secs(10)) {
                Err(error) => json!({"error": error.to_string()}),
                Ok(parsed) => json!({
                    "schedule": schedule(&parsed.schedule),
                    "expression": parsed.expression,
                    "next": parsed.schedule.next_after(*now),
                    "latestDue": parsed.schedule.latest_due(*now, now + 90 * DAY_MS + 12_345),
                }),
            },
        )
        .collect();
    json!({"text": text, "answers": answers})
}

/// Keeps the events a source published.
#[derive(Clone, Default)]
struct Kept {
    events: Arc<Mutex<Vec<NewEvent>>>,
    closed: bool,
}

impl Publisher for Kept {
    fn publish(&self, event: NewEvent) -> Result<(), PublisherClosed> {
        if self.closed {
            return Err(PublisherClosed);
        }
        self.events.lock().unwrap().push(event);
        Ok(())
    }
}

impl Kept {
    fn context(&self) -> StartContext {
        StartContext {
            publisher: Arc::new(self.clone()),
            last_fired_ms: None,
        }
    }
}

/// Whether a source starts with these options, or the refusal.
async fn start(kind: SourceKind, name: &str, options: Value) -> Value {
    let mut case = json!({"kind": kind, "name": name, "options": options});
    match kind.start(name, options, Kept::default().context()) {
        Ok(handle) => handle.stop().await.unwrap(),
        Err(error) => case["error"] = json!(error.to_string()),
    }
    case
}

async fn starts() -> Value {
    let mut cases = Vec::new();
    for options in [
        json!({"every": "1h"}),
        json!({"every": "1h", "tz": "UTC"}),
        json!({"every": "1h", "tz": null, "cron": null}),
        json!({"cron": "@yearly"}),
        json!({"at": "2100-01-01T00:00:00Z"}),
        json!({}),
        json!({"every": "1m", "cron": "@hourly"}),
        json!({"every": "1m", "at": "2100-01-01T00:00:00Z", "cron": "@hourly"}),
        json!({"every": "1m", "tz": "Europe/Paris"}),
        json!({"every": "1m", "jitter": "5s"}),
        json!({"every": 5}),
        json!({"every": "0s"}),
        json!({"every": "10"}),
        json!({"every": ""}),
        json!({"cron": "* * * *"}),
        json!({"at": "soon"}),
        json!("every 5m"),
        json!([]),
        Value::Null,
    ] {
        cases.push(start(SourceKind::Timer, "tick", options).await);
    }
    for name in [
        "a/b",
        "",
        "a b",
        "+",
        "#",
        "é",
        "a+",
        "A-_.:@~9",
        "\"q\"",
        &"n".repeat(250),
        &"n".repeat(251),
    ] {
        cases.push(start(SourceKind::Timer, name, json!({"every": "1h"})).await);
    }
    for options in [
        json!({"path": "/"  , "recursive": false}),
        json!({"path": "/", "recursive": false, "glob": "*.md", "debounce_ms": 0, "trust": "untrusted"}),
        json!({"path": "/", "recursive": false, "glob": null}),
        json!({"path": "/", "recursive": false, "glob": "[a"}),
        json!({"path": "/", "recursive": false, "glob": "{a"}),
        json!({"path": "/", "recursive": false, "glob": "[c-a]"}),
        json!({"path": "/no/such/folder"}),
        json!({}),
        json!({"path": 5}),
        json!({"path": "/", "recursive": null}),
        json!({"path": "/", "recursive": "yes"}),
        json!({"path": "/", "debounce_ms": -1}),
        json!({"path": "/", "debounce_ms": 1.5}),
        json!({"path": "/", "trust": "anyone"}),
        json!({"path": "/", "debounceMs": 5}),
    ] {
        cases.push(start(SourceKind::Watch, "inbox", options).await);
    }
    cases.push(start(SourceKind::Watch, "a/b", json!({"path": "/"})).await);
    for options in [
        json!({"token": "t"}),
        json!({"hmac_secret": "s"}),
        json!({"token": "", "hmac_secret": "s"}),
        json!({"token": "t", "bind": "[::1]:0"}),
        json!({"token": "t", "bind": "127.9.9.9:0"}),
        json!({"token": "t", "bind": "0.0.0.0:0", "allow_remote": true}),
        json!({"token": "t", "bind": "0.0.0.0:0"}),
        json!({"token": "t", "bind": "[::]:0"}),
        json!({"token": "t", "bind": "[::ffff:127.0.0.1]:0"}),
        json!({"token": "t", "bind": "192.0.2.1:80"}),
        json!({"token": "t", "bind": "127.0.0.1"}),
        json!({"token": "t", "bind": "localhost:0"}),
        json!({"token": "t", "bind": "127.1:0"}),
        json!({"token": "t", "bind": "127.0.0.01:0"}),
        json!({"token": "t", "bind": "+127.0.0.1:0"}),
        json!({"token": "t", "bind": "127.0.0.1:5:80"}),
        json!({"token": "t", "bind": "[[::1]:5]:80"}),
        json!({"token": "t", "bind": "[127.0.0.1]:80"}),
        json!({"token": "t", "bind": "127.0.0.1:65536"}),
        json!({"token": "t", "bind": "127.0.0.1:"}),
        json!({"token": "t", "bind": ""}),
        json!({"token": "t", "path": "hook"}),
        json!({"token": "t", "path": ""}),
        json!({}),
        json!({"token": ""}),
        json!({"token": null}),
        json!({"token": 5}),
        json!({"token": "t", "max_body_bytes": -1}),
        json!({"token": "t", "max_body_bytes": "1"}),
        json!({"token": "t", "allow_remote": null}),
        json!({"token": "t", "secret": "x"}),
    ] {
        cases.push(start(SourceKind::Webhook, "inbox", options).await);
    }
    cases.push(start(SourceKind::Webhook, "a/b", json!({"token": "t"})).await);
    cases.into()
}

/// What is sent on one connection to a hook, a char a byte.
struct Exchange {
    options: Value,
    sent: String,
    /// The client sends its end of the stream after `sent`.
    ends: bool,
    /// The runtime takes no more events.
    closed: bool,
}

fn exchange(options: Value, sent: impl Into<String>) -> Exchange {
    Exchange {
        options,
        sent: sent.into(),
        ends: false,
        closed: false,
    }
}

/// A `POST /` with these headers (each with its line end) and this body.
fn post(headers: &str, body: &str) -> String {
    format!(
        "POST / HTTP/1.1\r\nHost: h\r\nAuthorization: Bearer t\r\n{headers}Content-Length: {}\r\n\r\n{body}",
        body.chars().count()
    )
}

fn sign(secret: &str, body: &str) -> String {
    let mut mac = Hmac::<Sha256>::new_from_slice(secret.as_bytes()).unwrap();
    mac.update(body.as_bytes());
    hex::encode(mac.finalize().into_bytes())
}

#[expect(clippy::too_many_lines, reason = "one list of probes")]
fn exchanges() -> Vec<Exchange> {
    let token = || json!({"token": "t"});
    let chunked = |headers: &str, body: &str| {
        format!("POST / HTTP/1.1\r\nHost: h\r\nAuthorization: Bearer t\r\n{headers}Transfer-Encoding: chunked\r\n\r\n{body}")
    };
    let mut all = Vec::new();
    // Bodies.
    for (headers, body) in [
        ("", ""),
        ("", "{}"),
        ("", "plain words"),
        ("", "{\"a\":1} x"),
        ("", " [1, 2.50, -0, \"\\u00e9\"] "),
        ("", "{\"a\":1,\"a\":2}"),
        ("", "\"\u{ff}\""),
        ("", "a\u{ff}b\u{c3}\u{a9}\u{e2}\u{82}z\u{f0}\u{9f}\u{98}"),
        ("", "\u{ed}\u{a0}\u{80}|\u{c0}\u{80}|\u{f5}|\u{f4}\u{90}\u{80}\u{80}|\u{e0}\u{80}"),
        ("", "\u{f0}\u{90}\u{80}|\u{e1}\u{80}|\u{ed}\u{9f}"),
        (
            "Content-Type: application/json\r\nUser-Agent: \t hook/1 \r\nX-GitHub-Event: push\r\nX-GitHub-Delivery: d\r\nX-GitLab-Event: g\r\nX-Request-Id: 1\r\nCookie: c\r\n",
            "1",
        ),
        ("x-request-id: one\r\nX-REQUEST-ID: two\r\n", "null"),
        ("X-Request-Id: caf\u{c3}\u{a9}\r\nUser-Agent:\r\n", "true"),
    ] {
        all.push(exchange(token(), post(headers, body)));
    }
    all.push(exchange(
        token(),
        post("", &format!("{}1{}", "[".repeat(127), "]".repeat(127))),
    ));
    all.push(exchange(
        token(),
        post("", &format!("{}1{}", "[".repeat(128), "]".repeat(128))),
    ));
    // Paths and methods, each checked before the token is.
    for (options, line) in [
        (json!({"token": "t", "path": "/hook"}), "POST /hook"),
        (json!({"token": "t", "path": "/hook"}), "POST /hook?x=1"),
        (json!({"token": "t", "path": "/hook"}), "POST /hook#frag"),
        (json!({"token": "t", "path": "/hook"}), "POST /hook/"),
        (json!({"token": "t", "path": "/hook"}), "POST /"),
        (json!({"token": "t", "path": "/hook"}), "GET /other"),
        (json!({"token": "t", "path": "/hook"}), "GET /hook"),
        (json!({"token": "t", "path": "/hook"}), "post /hook"),
        (json!({"token": "t", "path": "/hook"}), "PUT /hook"),
        (
            json!({"token": "t", "path": "/hook"}),
            "POST http://h/hook?q",
        ),
        (json!({"token": "t", "path": "/hook"}), "POST /%68ook"),
        (json!({"token": "t"}), "POST http://h"),
        (json!({"token": "t"}), "OPTIONS *"),
        (json!({"token": "t"}), "HEAD /"),
    ] {
        all.push(exchange(
            options,
            format!("{line} HTTP/1.1\r\nHost: h\r\nContent-Length: 0\r\n\r\n"),
        ));
    }
    // Auth.
    for header in [
        "Authorization: Bearer t\r\n",
        "AUTHORIZATION:Bearer t\r\n",
        "Authorization: bearer t\r\n",
        "Authorization: Bearer  t\r\n",
        "Authorization: Bearer t \r\n",
        "Authorization: Bearer tt\r\n",
        "Authorization: Bearer\r\n",
        "Authorization: Bearer x\r\nAuthorization: Bearer t\r\n",
        "Authorization: Bearer t\r\nAuthorization: Bearer x\r\n",
        "",
    ] {
        all.push(exchange(
            token(),
            format!("POST / HTTP/1.1\r\nHost: h\r\n{header}Content-Length: 1\r\n\r\n1"),
        ));
    }
    let signed = sign("s", "1");
    for header in [
        format!("X-Signature-256: sha256={signed}\r\n"),
        format!("X-Signature-256: sha256={}\r\n", signed.to_uppercase()),
        format!("X-Signature-256: SHA256={signed}\r\n"),
        format!("X-Signature-256: {signed}\r\n"),
        format!("X-Signature-256: sha256={}\r\n", &signed[..62]),
        format!("X-Signature-256: sha256={signed}00\r\n"),
        format!("X-Signature-256: sha256={}\r\n", sign("s", "2")),
        format!("X-Signature-256: sha256={}zz\r\n", &signed[..62]),
        "X-Signature-256: sha256=\r\n".to_string(),
        String::new(),
    ] {
        all.push(exchange(
            json!({"hmac_secret": "s"}),
            format!("POST / HTTP/1.1\r\nHost: h\r\n{header}Content-Length: 1\r\n\r\n1"),
        ));
    }
    all.push(exchange(
        json!({"token": "t", "hmac_secret": "s"}),
        post(&format!("X-Signature-256: sha256={signed}\r\n"), "1"),
    ));
    all.push(exchange(
        json!({"token": "t", "hmac_secret": "s"}),
        post("", "1"),
    ));
    // Lengths and limits.
    let small = || json!({"token": "t", "max_body_bytes": 4});
    all.push(exchange(small(), post("", "1234")));
    all.push(exchange(small(), post("", "12345")));
    all.push(exchange(small(), chunked("", "4\r\n1234\r\n0\r\n\r\n")));
    all.push(exchange(
        small(),
        chunked("", "2\r\n12\r\n3\r\n345\r\n0\r\n\r\n"),
    ));
    all.push(exchange(
        json!({"token": "t", "max_body_bytes": 0}),
        post("", ""),
    ));
    for headers in [
        "Content-Length: 1\r\nContent-Length: 1\r\n",
        "Content-Length: 1\r\nContent-Length: 2\r\n",
        "Content-Length: +1\r\n",
        "Content-Length: -1\r\n",
        "Content-Length: 1, 1\r\n",
        "Content-Length: \r\n",
        "Content-Length: 99999999999999999999\r\n",
        "",
    ] {
        all.push(exchange(
            token(),
            format!("POST / HTTP/1.1\r\nHost: h\r\nAuthorization: Bearer t\r\n{headers}\r\n1"),
        ));
    }
    // Chunked bodies.
    for body in [
        "0\r\n\r\n",
        "1\r\n1\r\n0\r\n\r\n",
        "A;name=value\r\n1234567890\r\n0\r\nTrailer: x\r\n\r\n",
        "0000001\r\n1\r\n0\r\n\r\n",
        "1 \r\n1\r\n0\r\n\r\n",
        "g\r\n1\r\n0\r\n\r\n",
        "\r\n1\r\n0\r\n\r\n",
        "1\r\n12\r\n0\r\n\r\n",
        "1\n1\n0\n\n",
        "fffffffffffffffff\r\n1",
    ] {
        all.push(exchange(token(), chunked("", body)));
    }
    all.push(exchange(
        token(),
        chunked("Content-Length: 3\r\n", "1\r\n1\r\n0\r\n\r\n"),
    ));
    all.push(exchange(
        token(),
        "POST / HTTP/1.1\r\nAuthorization: Bearer t\r\nTransfer-Encoding: gzip\r\n\r\n",
    ));
    all.push(exchange(
        token(),
        "POST / HTTP/1.1\r\nAuthorization: Bearer t\r\nTransfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n",
    ));
    all.push(exchange(
        token(),
        "POST / HTTP/1.0\r\nAuthorization: Bearer t\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
    ));
    // Connections kept and closed, several requests on one.
    all.push(exchange(token(), post("", "1") + &post("", "2")));
    all.push(exchange(
        token(),
        post("Connection: close\r\n", "1") + &post("", "2"),
    ));
    all.push(exchange(
        token(),
        post("Connection: Keep-Alive, CLOSE\r\n", "1"),
    ));
    all.push(exchange(
        token(),
        "POST / HTTP/1.0\r\nAuthorization: Bearer t\r\nContent-Length: 1\r\n\r\n1",
    ));
    all.push(exchange(
        token(),
        "POST / HTTP/1.0\r\nAuthorization: Bearer t\r\nConnection: keep-alive\r\nContent-Length: 1\r\n\r\n1",
    ));
    all.push(exchange(
        token(),
        format!("GET / HTTP/1.1\r\nHost: h\r\n\r\n{}", post("", "1")),
    ));
    all.push(exchange(
        token(),
        format!(
            "GET / HTTP/1.1\r\nHost: h\r\nContent-Length: 3\r\n\r\nabc{}",
            post("", "1")
        ),
    ));
    all.push(exchange(token(), format!("\r\n\r\n{}", post("", "1"))));
    all.push(exchange(token(), post("", "1").replace("\r\n", "\n")));
    all.push(exchange(token(), post("Expect: 100-continue\r\n", "1")));
    // Not requests.
    for sent in [
        "nonsense\r\n\r\n",
        "POST /\r\n\r\n",
        "POST / HTTP/2.0\r\n\r\n",
        "POST / HTTP/1.2\r\n\r\n",
        "POST  / HTTP/1.1\r\n\r\n",
        "POST / HTTP/1.1 \r\n\r\n",
        "POST /a b HTTP/1.1\r\n\r\n",
        "P(ST / HTTP/1.1\r\n\r\n",
        "POST hook HTTP/1.1\r\n\r\n",
        "POST /\u{c3}\u{a9} HTTP/1.1\r\n\r\n",
        "POST / HTTP/1.1\r\nno colon\r\n\r\n",
        "POST / HTTP/1.1\r\nBad Name: x\r\n\r\n",
        "POST / HTTP/1.1\r\nName : x\r\n\r\n",
        "POST / HTTP/1.1\r\n: x\r\n\r\n",
        "POST / HTTP/1.1\r\nName: a\u{0}b\r\n\r\n",
        "POST / HTTP/1.1\r\nName: a\r\n folded\r\n\r\n",
        "POST / HTTP/1.1\r\nName: a\rb\r\n\r\n",
        "\u{16}\u{3}\u{1}\u{0}\u{5}",
    ] {
        all.push(exchange(token(), sent));
    }
    all.push(exchange(
        token(),
        format!("POST / HTTP/1.1\r\n{}\r\n", "a: b\r\n".repeat(101)),
    ));
    all.push(exchange(
        token(),
        format!("GET / HTTP/1.1\r\n{}\r\n", "a: b\r\n".repeat(100)),
    ));
    // A client that ends early, and a runtime that has closed.
    for sent in [
        "",
        "POST / HT",
        "POST / HTTP/1.1\r\nAuthorization: Bearer t\r\nContent-Length: 5\r\n\r\n12",
        "POST / HTTP/1.1\r\nAuthorization: Bearer t\r\nTransfer-Encoding: chunked\r\n\r\n5\r\n12",
    ] {
        all.push(Exchange {
            ends: true,
            ..exchange(token(), sent)
        });
    }
    all.push(Exchange {
        closed: true,
        ..exchange(token(), post("", "1"))
    });
    all
}

/// Every status answered on one connection, whether the hook then closed it
/// (a second without another byte says it did not), and what was published.
async fn run(exchange: Exchange) -> Value {
    let kept = Kept {
        closed: exchange.closed,
        ..Kept::default()
    };
    let hook = SourceKind::Webhook
        .start("inbox", exchange.options.clone(), kept.context())
        .unwrap();
    let mut stream = TcpStream::connect(hook.local_addr().unwrap())
        .await
        .unwrap();
    let bytes: Vec<u8> = exchange
        .sent
        .chars()
        .map(|letter| u8::try_from(u32::from(letter)).unwrap())
        .collect();
    stream.write_all(&bytes).await.unwrap();
    if exchange.ends {
        stream.shutdown().await.unwrap();
    }
    let mut answer = Vec::new();
    let mut closes = false;
    while let Ok(read) =
        tokio::time::timeout(Duration::from_secs(1), stream.read_buf(&mut answer)).await
    {
        // A reset is a close too: the hook had bytes it never read.
        if matches!(read, Ok(0) | Err(_)) {
            closes = true;
            break;
        }
    }
    let answer = String::from_utf8(answer).unwrap();
    let statuses: Vec<u16> = answer
        .split("HTTP/1.")
        .skip(1)
        .map(|head| head[2..5].parse().unwrap())
        .collect();
    let _ = hook.stop().await;
    // As text: a body as deep as JSON goes is one deeper inside its event.
    let events: Vec<String> = kept
        .events
        .lock()
        .unwrap()
        .iter()
        .map(|event| serde_json::to_string(event).unwrap())
        .collect();
    json!({
        "options": exchange.options,
        "sent": exchange.sent,
        "ends": exchange.ends,
        "runtimeClosed": exchange.closed,
        "statuses": statuses,
        "closes": closes,
        "events": events,
    })
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let mut running = Vec::new();
    for exchange in exchanges() {
        running.push(tokio::spawn(run(exchange)));
    }
    let mut exchanges = Vec::new();
    for exchange in running {
        exchanges.push(exchange.await?);
    }
    let durations: Value = DURATIONS
        .iter()
        .map(|text| {
            json!({
                "text": text,
                "withSeconds": parse_duration(text, DurationUnits::WithSeconds),
                "fromMinutes": parse_duration(text, DurationUnits::FromMinutes),
            })
        })
        .collect();
    let instants: Value = INSTANTS
        .iter()
        .map(|text| json!({"text": text, "unixMs": parse_instant(text)}))
        .collect();
    let schemas: Vec<Value> = [SourceKind::Timer, SourceKind::Watch, SourceKind::Webhook]
        .into_iter()
        .map(|kind| json!({"kind": kind, "schema": kind.options_schema()}))
        .collect();
    let golden = json!({
        "clocks": CLOCKS,
        "durations": durations,
        "instants": instants,
        "crons": CRONS.iter().map(|text| cron(text)).collect::<Value>(),
        "sentences": SENTENCES.iter().map(|text| sentence(text)).collect::<Value>(),
        "globPaths": GLOB_PATHS,
        "globs": globs(),
        "schemas": schemas,
        "starts": starts().await,
        "exchanges": exchanges,
    });
    std::fs::create_dir_all(Path::new(GOLDEN).parent().unwrap())?;
    // One line a case: a changed answer is one changed line.
    let sections: Vec<String> = golden
        .as_object()
        .unwrap()
        .iter()
        .map(|(section, cases)| {
            let cases: Vec<String> = cases
                .as_array()
                .unwrap()
                .iter()
                .map(Value::to_string)
                .collect();
            format!("{}: [\n{}\n]", json!(section), cases.join(",\n"))
        })
        .collect();
    let text = format!("{{\n{}\n}}\n", sections.join(",\n"));
    std::fs::write(GOLDEN, text)?;
    Ok(())
}
