//! Reading a Scheme cell's printed value. The kernel prints a cell's last
//! value as data, and a kernel function's reply is a hash, so a cell that
//! ends in `(bash …)`, `(fs-read …)` or `(edit …)` settles with
//! `#<hashmap {` and one `'key: value,` row per field: strings quoted and
//! escaped onto one line as Chez writes them, nested values indented
//! further. The card reads the fields it shows better than the dump does;
//! anything that is not such a print is left as it came. Transcripts from
//! before the kernel wrote values as Chez does (`#true`, Rust's `\u{1b}`
//! escapes) read the same, for one release.

/// The top-level fields of one printed hash, values as printed.
pub(crate) struct PrintedHash<'a> {
    fields: Vec<(&'a str, &'a str)>,
}

/// What a printed `bash` value says of its command.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct BashOutcome {
    /// The command's exit code once it has one.
    pub(crate) exit_code: Option<i64>,
    /// The command was still running when the cell ended.
    pub(crate) running: bool,
    pub(crate) timed_out: bool,
}

impl<'a> PrintedHash<'a> {
    /// The fields of `text` when all of it is one printed hash.
    pub(crate) fn parse(text: &'a str) -> Option<PrintedHash<'a>> {
        let body = text
            .trim()
            .strip_prefix("#<hashmap {")?
            .strip_suffix("}>")?;
        let mut fields: Vec<(&str, &str)> = Vec::new();
        let mut offset = 0usize;
        for line in body.split_inclusive('\n') {
            let start = offset;
            offset += line.len();
            // A field's row is indented once; a deeper row continues the
            // value above it.
            let field = line.strip_prefix("    '").and_then(|row| {
                let (key, _) = row.split_once(": ")?;
                (!key.is_empty() && !key.contains(char::is_whitespace)).then_some(key)
            });
            match field {
                Some(key) => {
                    let value = start + "    '".len() + key.len() + ": ".len();
                    fields.push((key, &body[value..offset]));
                }
                None => {
                    if let Some((_, value)) = fields.last_mut() {
                        *value = &body[start - value.len()..offset];
                    }
                }
            }
        }
        for (_, value) in &mut fields {
            let trimmed = value.trim_end();
            *value = trimmed.strip_suffix(',').unwrap_or(trimmed);
        }
        Some(PrintedHash { fields })
    }

    /// One field's value as printed.
    pub(crate) fn raw(&self, key: &str) -> Option<&'a str> {
        self.fields
            .iter()
            .find(|(name, _)| *name == key)
            .map(|(_, value)| *value)
    }

    /// One string field's text, its escapes read.
    pub(crate) fn string(&self, key: &str) -> Option<String> {
        let quoted = self.raw(key)?.strip_prefix('"')?.strip_suffix('"')?;
        let mut text = String::with_capacity(quoted.len());
        let mut chars = quoted.chars();
        while let Some(next) = chars.next() {
            if next != '\\' {
                text.push(next);
                continue;
            }
            match chars.next()? {
                'n' => text.push('\n'),
                'r' => text.push('\r'),
                't' => text.push('\t'),
                'a' => text.push('\u{7}'),
                'b' => text.push('\u{8}'),
                'v' => text.push('\u{b}'),
                'f' => text.push('\u{c}'),
                '0' => text.push('\0'),
                // Chez's `\x1B;`.
                'x' => {
                    let digits: String = chars.by_ref().take_while(|digit| *digit != ';').collect();
                    text.push(char::from_u32(u32::from_str_radix(&digits, 16).ok()?)?);
                }
                // Rust's `\u{1b}`, in older transcripts.
                'u' => {
                    let digits: String = chars
                        .by_ref()
                        .skip(1)
                        .take_while(|digit| *digit != '}')
                        .collect();
                    text.push(char::from_u32(u32::from_str_radix(&digits, 16).ok()?)?);
                }
                other => text.push(other),
            }
        }
        Some(text)
    }

    /// The command outcome of a printed `bash` value: a job handle, a
    /// finished command's result, or a snapshot of one still running.
    pub(crate) fn bash_outcome(&self) -> Option<BashOutcome> {
        self.raw("job")?;
        self.raw("pid")?;
        Some(BashOutcome {
            running: is_true(self.raw("running")?),
            exit_code: self.raw("exit-code").and_then(|code| code.parse().ok()),
            timed_out: self.raw("timed-out").is_some_and(is_true),
        })
    }
}

/// A printed true: `#t`, or `#true` in older transcripts.
fn is_true(printed: &str) -> bool {
    matches!(printed, "#t" | "#true")
}

#[cfg(test)]
mod tests {
    use super::*;

    const BASH: &str = "#<hashmap {\n    'running: #false,\n    'exit-code: 101,\n    'output: \"a \\\"b\\\"\\n\\tc \\u{1b}[0m\",\n    'tests: #<hashmap {\n        'failed: 2,\n        'output: \"inner\",\n    }>,\n    'timed-out: #false,\n    'job: \"j3\",\n    'pid: 4242,\n}>";

    /// A printed hash reads back by field: a string's escapes are undone, a
    /// nested hash stays inside its own field, and a value that is not one
    /// printed hash is not read at all.
    #[test]
    fn a_printed_hash_reads_back_by_field() {
        let hash = PrintedHash::parse(BASH).expect("a printed hash");
        assert_eq!(
            (
                hash.string("output"),
                hash.raw("exit-code"),
                hash.raw("tests"),
                hash.bash_outcome(),
                PrintedHash::parse("(1 2 3)").is_some(),
                PrintedHash::parse("#<hashmap {}>").map(|empty| empty.fields.len()),
            ),
            (
                Some("a \"b\"\n\tc \u{1b}[0m".to_string()),
                Some("101"),
                Some("#<hashmap {\n        'failed: 2,\n        'output: \"inner\",\n    }>"),
                Some(BashOutcome {
                    exit_code: Some(101),
                    running: false,
                    timed_out: false,
                }),
                false,
                Some(0),
            )
        );
    }
    /// A reply as the kernel prints it now, Chez's `write`: `#t`/`#f`, and a
    /// string's controls as `\xHEX;`.
    #[test]
    fn a_reply_written_as_chez_writes_it_reads_back() {
        let bash = PrintedHash::parse("#<hashmap {\n    'running: #t,\n    'exit-code: 0,\n    'output: \"a\\tb \\x1B;[0m\\x7F;\\a\",\n    'timed-out: #f,\n    'job: \"j4\",\n    'pid: 7,\n}>").expect("a printed hash");
        assert_eq!(
            (bash.string("output"), bash.bash_outcome()),
            (
                Some("a\tb \u{1b}[0m\u{7f}\u{7}".to_string()),
                Some(BashOutcome {
                    exit_code: Some(0),
                    running: true,
                    timed_out: false,
                }),
            )
        );
    }

    /// Two replies as the kernel really prints them (captured from a cell's
    /// result): a failed command, and a file read whose `lines` field is a
    /// quoted list of nested hashes ahead of the `text` the card shows.
    #[test]
    fn replies_captured_from_the_kernel_read_back() {
        let bash = PrintedHash::parse("#<hashmap {\n    'timed-out: #false,\n    'tests: #false,\n    'exit-code: 3,\n    'handle: #false,\n    'running: #false,\n    'truncated: #false,\n    'pid: 536870912,\n    'duration-ms: 2,\n    'cached: #false,\n    'output: \"hi\\nthere\\n\",\n    'job: \"91ad66a38e7b4beabf74cb42cc8aa1da\",\n}>").expect("the command's reply");
        let read = PrintedHash::parse("#<hashmap {\n    'lines: '(#<hashmap {\n        'anchor: \"1:rto\",\n        'line: 1,\n        'text: \"abc\",\n    }> #<hashmap {\n        'anchor: \"2:czm\",\n        'line: 2,\n        'text: \"\\\"q\\\"\\tz\",\n    }>),\n    'end: 2,\n    'encoding: \"utf-8\",\n    'line-ends: \"lf\",\n    'truncated: #false,\n    'text: \"a.txt (lines 1-2 of 2)\\n1:rto|abc\\n2:czm|\\\"q\\\"\\tz\",\n    'start: 1,\n    'final-newline: #true,\n    'path: \"a.txt\",\n    'total-lines: 2,\n}>").expect("the read's reply");
        assert_eq!(
            (
                bash.string("output"),
                bash.bash_outcome(),
                read.string("text"),
                read.string("path"),
                read.raw("total-lines"),
            ),
            (
                Some("hi\nthere\n".to_string()),
                Some(BashOutcome {
                    exit_code: Some(3),
                    running: false,
                    timed_out: false,
                }),
                Some("a.txt (lines 1-2 of 2)\n1:rto|abc\n2:czm|\"q\"\tz".to_string()),
                Some("a.txt".to_string()),
                Some("2"),
            )
        );
    }
}
