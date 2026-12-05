//! The file tools through a real session kernel over the session's real
//! `fs.*` handlers, on real files under temporary directories.

use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use crate::fs_edit::{ContextMark, EditFact, FsEditHost, RereadFact, SeenFiles};
use crate::fs_search::{FsOperation, FsSearchHost, SearchFact};
use crate::kernel::scheme::SchemeKernelProvisioner;
use crate::kernel::shared::{
    host_handler, HostRequestHandlers, HostRequestPayload, KernelDiffDisplay,
};
use crate::kernel::spill::SpillStore;
use crate::symbol_index::{register_symbol_handler, SymbolFact, SymbolIndex};
use crate::tools::kernel_cell::{
    ExecuteStatus, KernelExecuteOptions, KernelExecutor, KernelProvisioner,
};

async fn kernel_over(handlers: HostRequestHandlers, cwd: &Path) -> Box<dyn KernelExecutor> {
    SchemeKernelProvisioner::new(handlers, cwd)
        .ensure(None, None)
        .await
        .unwrap()
}

/// The value of `expression` as JSON, or the error it raised.
async fn value(kernel: &dyn KernelExecutor, expression: &str) -> Result<Value, String> {
    let result = kernel
        .execute(
            &format!("(display (value->jsexpr-string {expression}))"),
            KernelExecuteOptions {
                signal: None,
                timeout_ms: None,
                on_stream: None,
                on_late_sent_agent_message: None,
                tool_call_id: None,
            },
        )
        .await
        .unwrap();
    // A call passing the deprecated options hash prints its notice first; the
    // notice itself is pinned in `deprecated/tests.rs`.
    let shown: String = result
        .stdout
        .lines()
        .filter(|line| !line.contains("'s options hash is deprecated"))
        .collect();
    match result.error {
        None => Ok(serde_json::from_str(&shown).unwrap()),
        Some(error) => Err(error.evalue),
    }
}

/// What the session's telemetry observers heard of one call.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Heard {
    Search(FsOperation, Option<usize>),
    Edit(EditFact),
    Reread(RereadFact),
}

#[tokio::test(flavor = "multi_thread")]
async fn calls_reach_the_session_handlers_which_shape_rereads_and_count_each_call() {
    let dir = tempfile::tempdir().unwrap();
    let session_dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("notes.txt");
    let lines = |second: &str| {
        let rest: Vec<String> = (3..=30).map(|number| format!("line {number}\n")).collect();
        format!("line 1\n{second}\n{}", rest.concat())
    };
    std::fs::write(&file, lines("line 2")).unwrap();
    let heard = Arc::new(Mutex::new(Vec::new()));
    let hear = |heard: &Arc<Mutex<Vec<Heard>>>| {
        let heard = Arc::clone(heard);
        move |fact| heard.lock().unwrap().push(fact)
    };
    let mut handlers = HostRequestHandlers::new();
    let search = hear(&heard);
    FsSearchHost {
        observer: Some(Arc::new(move |fact: SearchFact| {
            search(Heard::Search(fact.operation, fact.results));
        })),
    }
    .register(&mut handlers);
    let reread = hear(&heard);
    let seen = Arc::new(SeenFiles::new(
        Some(SpillStore::for_session_dir(session_dir.path())),
        /*window_turns*/ 8,
        Some(Arc::new(move |fact| reread(Heard::Reread(fact)))),
    ));
    seen.bind(Arc::new(|| {
        Box::pin(async {
            ContextMark {
                turn: 3,
                compacted_at_ms: None,
            }
        })
    }));
    let edited = hear(&heard);
    FsEditHost {
        observer: Some(Arc::new(move |fact| edited(Heard::Edit(fact)))),
        seen: Some(seen),
        prefetch: None,
    }
    .register(&mut handlers);
    let kernel = kernel_over(handlers, dir.path()).await;
    // What a read shows of a file seen before, and the lines it still holds.
    let read = "(let ([view (fs-read \"notes.txt\")])
                  (list (if (and (assq 'seen view) #t) (cdr (assq 'state (cdr (assq 'seen view)))) #f)
                        (length (cdr (assq 'lines view)))))";
    let first = value(kernel.as_ref(), read).await;
    let again = value(kernel.as_ref(), read).await;
    std::fs::write(&file, lines("line two")).unwrap();
    let changed = value(kernel.as_ref(), read).await;
    let found = value(
        kernel.as_ref(),
        "(length (cdr (assq 'matches (fs-grep \"line two\"))))",
    )
    .await;
    let applied = value(
        kernel.as_ref(),
        "(cdr (assq 'applied (fs-edit \"notes.txt\" '((replace . 2) (text . \"line 2\")) (list (cons 'view (fs-read \"notes.txt\" '((end . 2))))))))",
    )
    .await;
    let after_own_edit = value(kernel.as_ref(), read).await;
    assert_eq!(
        (
            [first, again, changed, found, applied, after_own_edit],
            heard.lock().unwrap().clone(),
        ),
        (
            [
                Ok(json!([false, 30])),
                Ok(json!(["unchanged", 30])),
                Ok(json!(["changed", 30])),
                Ok(json!(1)),
                Ok(json!(true)),
                Ok(json!(["unchanged", 30])),
            ],
            vec![
                Heard::Edit(EditFact::Read { lines: 30 }),
                Heard::Reread(RereadFact::Unchanged),
                Heard::Edit(EditFact::Read { lines: 30 }),
                Heard::Reread(RereadFact::Diff),
                Heard::Edit(EditFact::Read { lines: 30 }),
                Heard::Search(FsOperation::Grep, Some(1)),
                Heard::Edit(EditFact::Read { lines: 2 }),
                Heard::Edit(EditFact::Applied { edits: 1 }),
                Heard::Reread(RereadFact::Unchanged),
                Heard::Edit(EditFact::Read { lines: 30 }),
            ],
        )
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn a_symbol_is_found_in_the_session_index_and_the_query_is_counted() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("src")).unwrap();
    std::fs::write(
        dir.path().join("src/lib.rs"),
        "pub fn quux_marker() {}\n\nfn caller() {\n    quux_marker();\n}\n",
    )
    .unwrap();
    let index = SymbolIndex::for_project(dir.path(), None);
    index.refresh();
    index.refreshed().await;
    let counted = Arc::new(Mutex::new(Vec::new()));
    let mut handlers = HostRequestHandlers::new();
    register_symbol_handler(
        &mut handlers,
        index,
        /*store*/ None,
        Some({
            let counted = Arc::clone(&counted);
            Arc::new(move |fact| counted.lock().unwrap().push(fact))
        }),
    );
    let kernel = kernel_over(handlers, dir.path()).await;
    let found = value(
        kernel.as_ref(),
        "(fs-symbol \"quux_marker\" '((max-references . 5)))",
    )
    .await;
    let refused = value(kernel.as_ref(), "(fs-symbol \"two words\")").await;
    assert_eq!(
        (found, refused, counted.lock().unwrap().clone()),
        (
            Ok(json!({
                "name": "quux_marker",
                "definitions": [{
                    "path": "src/lib.rs",
                    "line": 1,
                    "text": "pub fn quux_marker() {}",
                    "kind": "fn",
                    "handle": null,
                }],
                "references": [{"path": "src/lib.rs", "line": 4, "text": "quux_marker();"}],
                "truncated": false,
                "partial": false,
                "text": "quux_marker: 1 definitions, 1 references\n\
                         def src/lib.rs:1 [fn] pub fn quux_marker() {}\n\
                         ref src/lib.rs:4 quux_marker();",
            })),
            Err(
                "Exception in fs-symbol: name must be one identifier, like \"SpillStore\" or \"load\""
                    .to_string()
            ),
            vec![SymbolFact {
                definitions: 1,
                references: 1,
                partial: false,
            }],
        )
    );
}

/// A session handler that never answers must not hold a stopped cell: the
/// engine cannot interrupt the wait, so the tool ends it.
#[tokio::test(flavor = "multi_thread")]
async fn a_call_ends_with_its_cell_and_the_kernel_stays_usable() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("here.txt"), "x\n").unwrap();
    let mut handlers = HostRequestHandlers::new();
    handlers.register(
        "fs.grep",
        host_handler(|_: HostRequestPayload| std::future::pending()),
    );
    let kernel = kernel_over(handlers, dir.path()).await;
    let started = Instant::now();
    let stopped = kernel
        .execute(
            "(fs-grep \"x\")",
            KernelExecuteOptions {
                signal: None,
                timeout_ms: Some(300),
                on_stream: None,
                on_late_sent_agent_message: None,
                tool_call_id: None,
            },
        )
        .await
        .unwrap();
    let stopped_within = started.elapsed();
    let after = value(
        kernel.as_ref(),
        "(map (lambda (entry) (cdr (assq 'path entry))) (cdr (assq 'entries (fs-find '((glob . \"*\"))))))",
    )
    .await;
    assert_eq!(
        (
            stopped.status,
            stopped.error.map(|error| error.ename),
            stopped_within < Duration::from_secs(10),
            after,
        ),
        (
            ExecuteStatus::Error,
            Some("Timeout".to_string()),
            true,
            Ok(json!(["here.txt"])),
        )
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn an_edit_takes_rows_and_view_lines_as_anchors_and_can_return_a_stale_patch_instead_of_raising(
) {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("list.txt");
    std::fs::write(&file, "one\ntwo\nthree\n").unwrap();
    let kernel = kernel_over(HostRequestHandlers::new(), dir.path()).await;
    let outcome = value(
        kernel.as_ref(),
        "(let* ([view (fs-read \"list.txt\")]
                [done (fs-edit \"list.txt\"
                               (list (cons 'replace (list (car (cdr (assq 'lines view))) 2)) (cons 'text \"uno\"))
                               (list (cons 'view view)))]
                [stale (fs-edit \"list.txt\" '((delete . 3)) (list (cons 'on-stale 'return) (cons 'view view)))])
           (list (cdr (assq 'applied done)) (cdr (assq 'check done))
                 (cdr (assq 'applied stale))
                 (map (lambda (entry) (cdr (assq 'edit entry))) (cdr (assq 'stale stale)))))",
    )
    .await;
    let no_such_line = value(
        kernel.as_ref(),
        "(fs-edit \"list.txt\" '((delete . 9)) (list (cons 'view (fs-read \"list.txt\"))))",
    )
    .await;
    assert_eq!(
        (
            outcome,
            no_such_line.is_err(),
            std::fs::read_to_string(&file).unwrap()
        ),
        (
            Ok(json!([true, null, false, [1]])),
            true,
            "uno\nthree\n".to_string(),
        )
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn a_unique_string_is_replaced_and_a_miss_says_where_it_diverges() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("words.txt");
    std::fs::write(&file, "alpha\r\nbeta\r\ngamma\r\n").unwrap();
    let kernel = kernel_over(HostRequestHandlers::new(), dir.path()).await;
    let replaced = value(
        kernel.as_ref(),
        "(fs-edit \"words.txt\" '((old . \"beta\") (new . \"BETA\")))",
    )
    .await;
    let missed = value(
        kernel.as_ref(),
        "(fs-edit \"words.txt\" '((old . \"BETx\") (new . \"q\")))",
    )
    .await;
    let repeated = value(
        kernel.as_ref(),
        "(fs-edit \"words.txt\" '((old . \"a\") (new . \"b\")))",
    )
    .await;
    let shown = pa_types::platform::canonicalize(&file).unwrap();
    assert_eq!(
        (replaced, missed, repeated, std::fs::read_to_string(&file).unwrap()),
        (
            Ok(json!({
                "path": shown.to_string_lossy(),
                "start-line": 2,
                "matched-by": "exact",
                "check": null,
                "text": format!(
                    "Edited {}\nnote: edited line 2 of words.txt, which this session has not read in its \
                     current state: read it to check the edit",
                    shown.display()
                ),
            })),
            Err("Exception in fs-edit: string not found in words.txt: old-str matches its first 3 of 4 characters \
                 and diverges at line 2, column 4:\n  file continues    \"A\\r\\ngamma\\r\\n\"\n  \
                 old-str continues \"x\""
                .to_string()),
            Err("Exception in fs-edit: found 4 occurrences in words.txt (on lines 1, 3), need exactly 1 — widen \
                 the snippet to make it unique"
                .to_string()),
            "alpha\r\nBETA\r\ngamma\r\n".to_string(),
        )
    );
}

/// An `edit` replaces its file whole, as `fs-write` and `fs-edit` do: a
/// temp file beside it is renamed onto it, so a daemon that dies mid-write
/// leaves the old text or the new, never part of either. A hard link made
/// before the edit still names the old file, and no temp file is left.
#[tokio::test(flavor = "multi_thread")]
async fn an_edit_replaces_its_file_whole_and_never_rewrites_it_in_place() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("notes.txt");
    std::fs::write(&file, "one\ntwo\n").unwrap();
    std::fs::hard_link(&file, dir.path().join("before.txt")).unwrap();
    let kernel = kernel_over(HostRequestHandlers::new(), dir.path()).await;
    let edited = value(
        kernel.as_ref(),
        r#"(cdr (assq 'start-line (fs-edit "notes.txt" '((old . "two") (new . "TWO")))))"#,
    )
    .await;
    let mut names: Vec<String> = std::fs::read_dir(dir.path())
        .unwrap()
        .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    names.sort();
    assert_eq!(
        (
            edited,
            std::fs::read_to_string(&file).unwrap(),
            std::fs::read_to_string(dir.path().join("before.txt")).unwrap(),
            names,
        ),
        (
            Ok(json!(2)),
            "one\nTWO\n".to_string(),
            "one\ntwo\n".to_string(),
            vec!["before.txt".to_string(), "notes.txt".to_string()],
        )
    );
}

/// Near misses an exact `edit` refuses: each normalization of the ladder
/// finds its one place and says so, a normalized match found twice fails as
/// ambiguous, and text pasted with `fs-read`'s anchors is refused with the
/// way out. Refused edits write nothing.
#[tokio::test(flavor = "multi_thread")]
async fn a_near_miss_edit_matches_by_the_first_normalization_that_finds_one_place() {
    let dir = tempfile::tempdir().unwrap();
    let kernel = kernel_over(HostRequestHandlers::new(), dir.path()).await;
    // (file, its text, the cell)
    let cases = [
        (
            "trailing.txt",
            "def f():\n    return 1\n",
            r#"(fs-edit "trailing.txt" '((old . "def f():  \n    return 1  ") (new . "def f():\n    return 2")))"#,
        ),
        (
            "crlf.txt",
            "alpha\r\nbeta\r\ngamma\r\n",
            r#"(fs-edit "crlf.txt" '((old . "alpha\nbeta") (new . "ALPHA\nBETA")))"#,
        ),
        (
            "indented.txt",
            "class A:\n    def f(self):\n        return 1\n\nx = 1\n",
            r#"(fs-edit "indented.txt" '((old . "def f(self):\n    return 1") (new . "def f(self):\n    return 2")))"#,
        ),
        (
            "quotes.txt",
            "msg = \u{201C}it\u{2019}s done\u{201D} \u{2014} ok\n",
            r#"(fs-edit "quotes.txt" '((old . "msg = \"it's done\" - ok") (new . "msg = \"it is done\"")))"#,
        ),
        (
            "escaped.txt",
            "a = 1\nb = \"x\"\n",
            r#"(fs-edit "escaped.txt" '((old . "a = 1\\nb = \\\"x\\\"") (new . "a = 2\\nb = \\\"y\\\"")))"#,
        ),
        (
            "twice.txt",
            "if a:\n    go()\nif b:\n    go()\n",
            r#"(fs-edit "twice.txt" '((old . "go()  ") (new . "stop()")))"#,
        ),
        (
            "anchored.txt",
            "one\ntwo\n",
            r#"(fs-edit "anchored.txt" '((old . "1:abc|one\n2:xyz|two") (new . "uno\ndos")))"#,
        ),
    ];
    let mut outcomes = Vec::new();
    for (name, text, cell) in cases {
        let file = dir.path().join(name);
        std::fs::write(&file, text).unwrap();
        let outcome = value(kernel.as_ref(), cell).await;
        outcomes.push((outcome, std::fs::read_to_string(&file).unwrap()));
    }
    // None of the files was read first, so each edit is also noted.
    let edited = |name: &str, lines: (u64, u64), by: &str, how: &str| {
        let shown = pa_types::platform::canonicalize(dir.path().join(name)).unwrap();
        let (line, last) = lines;
        let note = if line == last {
            format!("line {line} of {name}, which this session has not read in its current state: read it")
        } else {
            format!("lines {line}-{last} of {name}, which this session has not read in its current state: read them")
        };
        Ok(json!({
            "path": shown.to_string_lossy(),
            "start-line": line,
            "matched-by": by,
            "check": null,
            "text": format!(
                "Edited {} (old-str matched {how} at line {line}; check the result)\nnote: edited {note} to check the edit",
                shown.display()
            ),
        }))
    };
    let trailing = "ignoring trailing whitespace on each line";
    assert_eq!(
        outcomes,
        vec![
            (
                edited("trailing.txt", (1, 2), "trailing-whitespace", trailing),
                "def f():\n    return 2\n".to_string(),
            ),
            (
                edited(
                    "crlf.txt",
                    (1, 2),
                    "line-ending",
                    "with CRLF and LF line endings read alike",
                ),
                "ALPHA\r\nBETA\r\ngamma\r\n".to_string(),
            ),
            (
                edited(
                    "indented.txt",
                    (2, 3),
                    "indentation",
                    "ignoring indentation (new-str re-indented to match)",
                ),
                "class A:\n    def f(self):\n        return 2\n\nx = 1\n".to_string(),
            ),
            (
                edited(
                    "quotes.txt",
                    (1, 1),
                    "unicode-punctuation",
                    "with curly quotes, dashes and non-breaking spaces read as ASCII",
                ),
                "msg = \"it is done\"\n".to_string(),
            ),
            (
                edited(
                    "escaped.txt",
                    (1, 2),
                    "unescaped",
                    "with old-str's literal \\n, \\t, \\\" and \\\\ escapes unescaped (new-str too)",
                ),
                "a = 2\nb = \"y\"\n".to_string(),
            ),
            (
                Err("Exception in fs-edit: found 2 occurrences in twice.txt (on lines 2, 4) ignoring \
                     indentation (new-str re-indented to match), need exactly 1 — widen the snippet to make it unique"
                    .to_string()),
                "if a:\n    go()\nif b:\n    go()\n".to_string(),
            ),
            (
                Err("Exception in fs-edit: old-str carries fs-read anchor prefixes (`LINE:abc|`), which are \
                     not in anchored.txt: drop them and pass the file's text alone, or edit those lines with \
                     fs-edit and their anchors"
                    .to_string()),
                "one\ntwo\n".to_string(),
            ),
        ]
    );
}

/// A miss past the whole ladder (one word of `old-str` changed, on its first
/// line) shows the file's lines where `old-str` most likely meant, found by
/// the lines that do match, and the first line pair that differs; an edit
/// whose `new-str` is already in the file, once, says it looks applied.
/// Neither writes anything.
#[tokio::test(flavor = "multi_thread")]
async fn a_miss_shows_the_closest_lines_or_that_the_edit_looks_applied() {
    let dir = tempfile::tempdir().unwrap();
    let kernel = kernel_over(HostRequestHandlers::new(), dir.path()).await;
    let total = "// totals\n\nfn total(price: u32, count: u32) -> u32 {\n    let subtotal = price * count;\n    let tax = subtotal / 10;\n    subtotal + tax\n}\n";
    let applied = "fn f() -> u32 {\n    let answer = compute(41) + 1;\n    answer\n}\n";
    std::fs::write(dir.path().join("total.rs"), total).unwrap();
    std::fs::write(dir.path().join("f.rs"), applied).unwrap();
    let near = value(
        kernel.as_ref(),
        r#"(fs-edit "total.rs" '((old . "    let subtotal = price * quantity;\n    let tax = subtotal / 10;\n    subtotal + tax") (new . "    price * quantity")))"#,
    )
    .await;
    let again = value(
        kernel.as_ref(),
        r#"(fs-edit "f.rs" '((old . "    let answer = compute(41);") (new . "    let answer = compute(41) + 1;")))"#,
    )
    .await;
    assert_eq!(
        (
            near,
            again,
            std::fs::read_to_string(dir.path().join("total.rs")).unwrap(),
            std::fs::read_to_string(dir.path().join("f.rs")).unwrap(),
        ),
        (
            Err("Exception in fs-edit: string not found in total.rs: old-str matches its first 27 of 84 characters \
                 and diverges at line 4, column 28:\n  file continues    \"count;\\n    let tax = subtotal / 10;\\n    subtotal + tax\\n}\\n\"\n  \
                 old-str continues \"quantity;\\n    let tax = subtotal / 10;\\n    subtotal + tax\"\n\
                 closest lines in the file (lines 3-7; the numbers are not part of the file):\n  \
                 3: fn total(price: u32, count: u32) -> u32 {\n  \
                 4:     let subtotal = price * count;\n  \
                 5:     let tax = subtotal / 10;\n  \
                 6:     subtotal + tax\n  \
                 7: }\n\
                 first difference, at line 4:\n  \
                 file    \"    let subtotal = price * count;\"\n  \
                 old-str \"    let subtotal = price * quantity;\""
                .to_string()),
            Err("Exception in fs-edit: string not found in f.rs, but new-str is, once, at line 2: this edit looks \
                 already applied; read the file before editing it again"
                .to_string()),
            total.to_string(),
            applied.to_string(),
        )
    );
}

/// The closest-lines search stays bounded on a large file: a 100,000-line
/// file with a near miss at its end answers well inside the stated bound
/// (5 s for the whole cell in a debug build; see the report's measurement),
/// with the right region.
#[tokio::test(flavor = "multi_thread")]
async fn the_closest_lines_of_a_100k_line_file_come_back_in_bounded_time() {
    let _unsaturated = crate::kernel::scheme::golden::CPU_SATURATION_LOCK
        .lock()
        .await;
    let dir = tempfile::tempdir().unwrap();
    let kernel = kernel_over(HostRequestHandlers::new(), dir.path()).await;
    let lines: Vec<String> = (1..=100_000)
        .map(|n| format!("let value_{n} = compute({n}) + {n};"))
        .collect();
    std::fs::write(dir.path().join("big.rs"), lines.join("\n") + "\n").unwrap();
    let old = format!(
        "{}\\nlet value_99991 = compite(99991) + 99991;\\n{}",
        lines[99_989], lines[99_991]
    );
    let started = Instant::now();
    let missed = value(
        kernel.as_ref(),
        &format!(r#"(fs-edit "big.rs" '((old . "{old}") (new . "gone")))"#),
    )
    .await;
    let elapsed = started.elapsed();
    eprintln!("closest lines over 100,000 lines: {elapsed:?}");
    let hint = missed
        .unwrap_err()
        .split_once("\nclosest lines in the file")
        .map(|(_, hint)| hint.to_string());
    assert_eq!(
        (hint, elapsed < Duration::from_secs(5)),
        (
            Some(format!(
                " (lines 99989-99993; the numbers are not part of the file):\n  \
                 99989: {}\n  99990: {}\n  99991: {}\n  99992: {}\n  99993: {}\n\
                 first difference, at line 99991:\n  \
                 file    \"let value_99991 = compute(99991) + 99991;\"\n  \
                 old-str \"let value_99991 = compite(99991) + 99991;\"",
                lines[99_988], lines[99_989], lines[99_990], lines[99_991], lines[99_992]
            )),
            true,
        )
    );
}

/// Each `edit` reaches the session's count by how it matched or why it did
/// not (`edit.fact`): every step of the ladder, a pasted `fs-read` anchor,
/// an ambiguous match, a miss, and an edit that looks already applied. A failure that is no match at all (a
/// missing file) counts nothing.
#[tokio::test(flavor = "multi_thread")]
async fn each_edit_is_counted_by_how_it_matched() {
    use crate::kernel::edit_matches::{register_edit_match_handler, EditMatch};
    let dir = tempfile::tempdir().unwrap();
    let (heard, mut received) = tokio::sync::mpsc::unbounded_channel();
    let mut handlers = HostRequestHandlers::new();
    register_edit_match_handler(
        &mut handlers,
        Some(Arc::new(move |outcome| {
            // A test that has ended no longer listens.
            let _ = heard.send(outcome);
        })),
    );
    let kernel = kernel_over(handlers, dir.path()).await;
    for (name, text) in [
        ("a.txt", "alpha\nbeta\n"),
        ("b.py", "def f():\n    return 1\n"),
        ("c.txt", "say \"hi\"\n"),
        ("d.txt", "one\ntwo\n"),
        ("e.txt", "same\nsame\n"),
        ("f.txt", "the quick brown fox jumps\n"),
    ] {
        std::fs::write(dir.path().join(name), text).unwrap();
        value(kernel.as_ref(), &format!("(fs-read {name:?})"))
            .await
            .unwrap();
    }
    let mut outcomes = Vec::new();
    for cell in [
        r#"(fs-edit "a.txt" '((old . "alpha") (new . "ALPHA")))"#,
        r#"(fs-edit "a.txt" '((old . "beta   ") (new . "BETA")))"#,
        r#"(fs-edit "b.py" '((old . "\treturn 1") (new . "\treturn 2")))"#,
        "(fs-edit \"c.txt\" '((old . \"say \u{201C}hi\u{201D}\") (new . \"say bye\")))",
        r#"(fs-edit "d.txt" '((old . "one\\ntwo") (new . "1\\n2")))"#,
        r#"(fs-edit "d.txt" '((old . "1:abc|1") (new . "x")))"#,
        r#"(fs-edit "e.txt" '((old . "same") (new . "other")))"#,
        r#"(fs-edit "e.txt" '((old . "absent") (new . "other")))"#,
        r#"(fs-edit "f.txt" '((old . "the slow brown fox") (new . "the quick brown fox jumps")))"#,
        // Not counted: the next outcome heard is the exact match after it.
        r#"(fs-edit "missing.txt" '((old . "x") (new . "y")))"#,
        r#"(fs-edit "a.txt" '((old . "ALPHA") (new . "alpha")))"#,
    ] {
        let missing = cell.contains("missing.txt");
        // Whether the edit applied or failed is the ladder's tests' concern.
        let _ = value(kernel.as_ref(), cell).await;
        if !missing {
            outcomes.push(
                tokio::time::timeout(Duration::from_secs(10), received.recv())
                    .await
                    .unwrap()
                    .unwrap(),
            );
        }
    }
    assert_eq!(
        outcomes,
        vec![
            EditMatch::Exact,
            EditMatch::TrailingWhitespace,
            EditMatch::Indentation,
            EditMatch::UnicodePunctuation,
            EditMatch::Unescaped,
            EditMatch::AnchorPrefix,
            EditMatch::Ambiguous,
            EditMatch::NotFound,
            EditMatch::AlreadyApplied,
            EditMatch::Exact,
        ]
    );
}

/// An `'old`/`'new` edit of lines the kernel has not read is applied with a
/// note: lines outside what `fs-read` showed, and any line of a file changed
/// on disk since it was read. An edit of lines it read is not noted, and the
/// lines below an edit move with it.
#[tokio::test(flavor = "multi_thread")]
async fn an_edit_of_unread_lines_is_applied_with_a_note() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("long.txt");
    let lines: Vec<String> = (1..=30).map(|number| format!("line {number}\n")).collect();
    std::fs::write(&file, lines.concat()).unwrap();
    let kernel = kernel_over(HostRequestHandlers::new(), dir.path()).await;
    let text = |old: &str, new: &str| {
        format!(r#"(cdr (assq 'text (fs-edit "long.txt" '((old . "{old}") (new . "{new}")))))"#)
    };
    let mut texts = vec![
        value(
            kernel.as_ref(),
            r#"(cdr (assq 'end (fs-read "long.txt" start: 1 end: 10)))"#,
        )
        .await,
        // Unread: noted.
        value(
            kernel.as_ref(),
            &text("line 20\\n", "line 20\\nline 20b\\n"),
        )
        .await,
        // Read before the edit above, which moved nothing above it.
        value(kernel.as_ref(), &text("line 5\\n", "line five\\n")).await,
    ];
    std::fs::write(&file, std::fs::read_to_string(&file).unwrap() + "line 31\n").unwrap();
    // Read, but the file changed on disk since.
    texts.push(value(kernel.as_ref(), &text("line 6\\n", "line six\\n")).await);
    let shown = pa_types::platform::canonicalize(&file).unwrap();
    let edited = format!("Edited {}", shown.display());
    assert_eq!(
        texts,
        vec![
            Ok(json!(10)),
            Ok(json!(format!(
                "{edited}\nnote: edited line 20 of long.txt, which this session has not read in its \
                 current state: read it to check the edit"
            ))),
            Ok(json!(edited)),
            Ok(json!(format!(
                "{edited}\nnote: long.txt changed on disk since this session last read it; edited line 6, \
                 which may not be what was read: read it to check the edit"
            ))),
        ]
    );
}

/// `fs-edit` and `fs-write` refuse a generated file (a generator's header
/// marker, a lockfile by name) and write nothing; `force: #t` changes it
/// anyway. Both the refusals and the forced calls are counted.
#[tokio::test(flavor = "multi_thread")]
async fn a_generated_file_is_refused_unless_forced() {
    use crate::kernel::edit_matches::{register_edit_match_handler, EditMatch};
    let dir = tempfile::tempdir().unwrap();
    let (heard, mut received) = tokio::sync::mpsc::unbounded_channel();
    let mut handlers = HostRequestHandlers::new();
    register_edit_match_handler(
        &mut handlers,
        Some(Arc::new(move |outcome| {
            // A test that has ended no longer listens.
            let _ = heard.send(outcome);
        })),
    );
    let kernel = kernel_over(handlers, dir.path()).await;
    let header = "// Code generated by stringer. DO NOT EDIT.\n\nconst A = 1\n";
    std::fs::write(dir.path().join("kinds.go"), header).unwrap();
    std::fs::write(dir.path().join("Cargo.lock"), "version = 4\n").unwrap();
    let mut outcomes = Vec::new();
    for cell in [
        r#"(fs-edit "kinds.go" '((old . "A = 1") (new . "A = 2")))"#,
        r#"(fs-write "Cargo.lock" "version = 3\n")"#,
        r#"(cdr (assq 'matched-by (fs-edit "kinds.go" '((old . "A = 1") (new . "A = 2")) force: #t)))"#,
        r#"(cdr (assq 'created (fs-write "Cargo.lock" "version = 3\n" force: #t)))"#,
    ] {
        outcomes.push(value(kernel.as_ref(), cell).await);
    }
    let mut facts = Vec::new();
    for _ in 0..6 {
        facts.push(
            tokio::time::timeout(Duration::from_secs(10), received.recv())
                .await
                .unwrap()
                .unwrap(),
        );
    }
    // Each fact is counted on its own task, in no set order.
    facts.sort_by_key(|fact| format!("{fact:?}"));
    assert_eq!(
        (
            outcomes,
            facts,
            std::fs::read_to_string(dir.path().join("kinds.go")).unwrap(),
            std::fs::read_to_string(dir.path().join("Cargo.lock")).unwrap(),
        ),
        (
            vec![
                Err("Exception in fs-edit: kinds.go is a generated file (its header says \"DO NOT EDIT\"), \
                     so a hand edit is lost the next time it is generated: change what it is generated from \
                     and run its generator, or pass force: #t to fs-edit to change it anyway; nothing was written"
                    .to_string()),
                Err("Exception in fs-write: Cargo.lock is a lockfile (Cargo.lock), so a hand edit is lost the \
                     next time it is generated: change its manifest and let the package manager regenerate it, \
                     or pass force: #t to fs-write to change it anyway; nothing was written"
                    .to_string()),
                Ok(json!("exact")),
                Ok(json!(false)),
            ],
            vec![
                EditMatch::Exact,
                EditMatch::Forced,
                EditMatch::Forced,
                EditMatch::GeneratedRefused,
                EditMatch::GeneratedRefused,
                EditMatch::UnreadLines,
            ],
            header.replace("A = 1", "A = 2"),
            "version = 3\n".to_string(),
        )
    );
}

/// A TypeScript project under `root` whose `tsc` is `script`. A child process
/// writes it, so no thread of this one can hold it open for writing while it
/// is being started.
#[cfg(unix)]
fn typescript_project(root: &Path, script: &str) {
    std::fs::write(root.join("tsconfig.json"), "{}\n").unwrap();
    std::fs::write(root.join("app.ts"), "let total = 1\n").unwrap();
    let bin = root.join("node_modules/.bin");
    std::fs::create_dir_all(&bin).unwrap();
    let written = pa_types::session_scope::std_command("sh")
        .arg("-c")
        .arg("printf '%s\\n' \"$1\" > tsc && chmod +x tsc")
        .arg("sh")
        .arg(format!("#!/bin/sh\n{script}"))
        .current_dir(&bin)
        .status()
        .unwrap();
    assert!(written.success());
}

/// Handlers that take what the edit checks send: each `edit_check.fact`
/// outcome and each `bash.completed` notice, in order.
#[cfg(unix)]
fn check_handlers() -> (
    HostRequestHandlers,
    tokio::sync::mpsc::UnboundedReceiver<Value>,
) {
    let (sent, received) = tokio::sync::mpsc::unbounded_channel();
    let mut handlers = HostRequestHandlers::new();
    for request in ["edit_check.fact", "bash.completed"] {
        let sent = sent.clone();
        handlers.register(
            request,
            host_handler(move |payload: HostRequestPayload| {
                // The receiver outlives every kernel of its test.
                let _ = sent.send(payload.data);
                async { Ok(json!({})) }
            }),
        );
    }
    (handlers, received)
}

/// The next payload the edit checks sent.
#[cfg(unix)]
async fn sent_next(received: &mut tokio::sync::mpsc::UnboundedReceiver<Value>) -> Value {
    tokio::time::timeout(Duration::from_secs(30), received.recv())
        .await
        .unwrap()
        .unwrap()
}

#[cfg(unix)]
const EDIT_APP: &str = "(let ([done (fs-edit \"app.ts\" '((append . \"total += 1\")))])
                          (list (cdr (assq 'check done)) (text-contains? (cdr (assq 'text done)) (cdr (assq 'check done)) at: \"end\")))";

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread")]
async fn an_edit_carries_its_files_check_and_the_outcome_is_counted() {
    let dir = tempfile::tempdir().unwrap();
    let root = pa_types::platform::canonicalize(dir.path()).unwrap();
    typescript_project(
        &root,
        "echo \"app.ts(2,1): error TS1005: ';' expected.\"\nexit 2",
    );
    let (handlers, mut received) = check_handlers();
    let kernel = kernel_over(handlers, &root).await;
    let checked = value(kernel.as_ref(), EDIT_APP).await.unwrap();
    let fact = sent_next(&mut received).await;
    // The check's line ends in how long it took.
    let (headline, diagnostics) = checked[0].as_str().unwrap().split_once('\n').unwrap();
    let headline: Vec<&str> = headline.split(" · ").take(2).collect();
    assert_eq!(
        (headline, diagnostics, &checked[1], fact),
        (
            vec![
                format!(
                    "[check: {0}/node_modules/.bin/tsc --noEmit --pretty false -p {0}",
                    root.display()
                )
                .as_str(),
                "exit 2",
            ],
            "app.ts(2,1): error TS1005: ';' expected.",
            &json!(true),
            json!({"type": "edit_check.fact", "outcome": "found", "kind": "tsc"}),
        )
    );
}

#[cfg(unix)]
/// The check blocks on a pipe the test opens only after the edit returned:
/// the edit never waits for it, and its diagnostics follow as a notice.
#[tokio::test(flavor = "multi_thread")]
async fn a_slow_check_lets_the_edit_return_and_reports_later_as_a_notice() {
    let dir = tempfile::tempdir().unwrap();
    let root = pa_types::platform::canonicalize(dir.path()).unwrap();
    let gate = root.join("gate");
    nix::unistd::mkfifo(&gate, nix::sys::stat::Mode::S_IRWXU).unwrap();
    typescript_project(
        &root,
        &format!(
            "read go < '{}'\necho \"app.ts(2,1): error TS1005: ';' expected.\"\nexit 2",
            gate.display()
        ),
    );
    let (handlers, mut received) = check_handlers();
    let kernel = kernel_over(handlers, &root).await;
    let checked = value(kernel.as_ref(), EDIT_APP).await.unwrap();
    let late = sent_next(&mut received).await;
    tokio::time::timeout(Duration::from_secs(30), tokio::fs::write(&gate, "go\n"))
        .await
        .unwrap()
        .unwrap();
    let found = sent_next(&mut received).await;
    let mut notice = sent_next(&mut received).await;
    let pid = notice["pid"].take();
    let tsc = format!(
        "{0}/node_modules/.bin/tsc --noEmit --pretty false -p {0}",
        root.display()
    );
    assert_eq!(
        (checked, late, found, pid.as_u64().is_some_and(|pid| pid > 0), notice),
        (
            json!([
                format!("[check: {tsc} · still running after 1.5 s; any diagnostics arrive as a [bash-done] notice]"),
                true,
            ]),
            json!({"type": "edit_check.fact", "outcome": "late", "kind": "tsc"}),
            json!({"type": "edit_check.fact", "outcome": "found", "kind": "tsc"}),
            true,
            json!({
                "type": "bash.completed",
                "pid": null,
                "command": format!("{tsc}  # check after editing app.ts"),
                "exitCode": 2,
                "output": "app.ts(2,1): error TS1005: ';' expected.",
                "outputTruncated": false,
            }),
        )
    );
}

/// `fs-write` creates a file (with its directories) and replaces one whole,
/// through the session's `fs.write` handler: each write is counted, a file
/// the model had read is then seen as what it wrote, and a directory is
/// refused.
#[tokio::test(flavor = "multi_thread")]
async fn fs_write_creates_and_replaces_files_through_the_session_handler() {
    let dir = tempfile::tempdir().unwrap();
    let session_dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("old.txt"), "one\ntwo\n").unwrap();
    let heard = Arc::new(Mutex::new(Vec::new()));
    let seen = Arc::new(SeenFiles::new(
        Some(SpillStore::for_session_dir(session_dir.path())),
        /*window_turns*/ 8,
        /*observer*/ None,
    ));
    seen.bind(Arc::new(|| {
        Box::pin(async {
            ContextMark {
                turn: 3,
                compacted_at_ms: None,
            }
        })
    }));
    let mut handlers = HostRequestHandlers::new();
    let edited = Arc::clone(&heard);
    FsEditHost {
        observer: Some(Arc::new(move |fact| edited.lock().unwrap().push(fact))),
        seen: Some(seen),
        prefetch: None,
    }
    .register(&mut handlers);
    let kernel = kernel_over(handlers, dir.path()).await;
    let created = value(
        kernel.as_ref(),
        "(let ([done (fs-write \"deep/er/new.txt\" \"alpha\\nbeta\\n\")])
           (list (cdr (assq 'path done)) (cdr (assq 'created done)) (cdr (assq 'total-lines done))))",
    )
    .await;
    let replaced = value(
        kernel.as_ref(),
        "(begin (fs-read \"old.txt\")
                (fs-write \"old.txt\" \"three\\n\")
                (cdr (assq 'state (cdr (assq 'seen (fs-read \"old.txt\"))))))",
    )
    .await;
    let refused = value(kernel.as_ref(), "(fs-write \"deep\" \"x\")").await;
    assert_eq!(
        (
            [created, replaced, refused],
            std::fs::read_to_string(dir.path().join("deep/er/new.txt")).unwrap(),
            std::fs::read_to_string(dir.path().join("old.txt")).unwrap(),
            heard.lock().unwrap().clone(),
        ),
        (
            [
                Ok(json!(["deep/er/new.txt", true, 2])),
                Ok(json!("unchanged")),
                Err("Exception in fs-write: deep is a directory".to_string()),
            ],
            "alpha\nbeta\n".to_string(),
            "three\n".to_string(),
            vec![
                EditFact::Written { created: true },
                EditFact::Read { lines: 2 },
                EditFact::Written { created: false },
                EditFact::Read { lines: 1 },
                EditFact::Failed {
                    operation: crate::fs_edit::FsEditOperation::Write
                },
            ],
        )
    );
}

/// A read's reply names the file's neighbours as handles, `(output-read ...)`
/// reads one, and both that read and an `fs-read` of the other neighbour
/// count as uses when the next read settles them.
#[tokio::test(flavor = "multi_thread")]
async fn a_read_carries_related_handles_that_ctx_page_reads() {
    use crate::kernel::spill::content_id;
    use crate::kernel::spill::host::{register_ctx_handlers, CtxObserver};
    use crate::prefetch::{PrefetchFact, Prefetcher};
    let dir = tempfile::tempdir().unwrap();
    let session_dir = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(dir.path().join("src/store")).unwrap();
    for (name, text) in [
        ("src/store.rs", "mod cache;\n\npub struct Store;\n"),
        ("src/store/tests.rs", "use super::Store;\n"),
        ("src/store/cache.rs", "pub struct Cache;\n"),
    ] {
        std::fs::write(dir.path().join(name), text).unwrap();
    }
    let store = SpillStore::for_session_dir(session_dir.path());
    let facts = Arc::new(Mutex::new(Vec::new()));
    let prefetch = Prefetcher::new(
        dir.path(),
        /*agent_dir*/ None,
        SymbolIndex::for_project(dir.path(), /*agent_dir*/ None),
        store.clone(),
        Some({
            let facts = Arc::clone(&facts);
            Arc::new(move |fact| facts.lock().unwrap().push(fact))
        }),
    )
    .without_budget();
    let mut handlers = HostRequestHandlers::new();
    FsEditHost {
        observer: None,
        seen: None,
        prefetch: Some(prefetch.clone()),
    }
    .register(&mut handlers);
    let observer: CtxObserver = Arc::new(move |_read, id: &str| prefetch.note_handle_read(id));
    register_ctx_handlers(&mut handlers, Some(&store), Some(&observer));
    let kernel = kernel_over(handlers, dir.path()).await;
    let read = value(
        kernel.as_ref(),
        "(let* ([view (fs-read \"src/store.rs\")]
                [related (cdr (assq 'related view))])
           (list related
                 (cdr (assq 'text (output-read (cdr (assq 'handle (car related))))))
                 (cdr (assq 'text view))))",
    )
    .await
    .unwrap();
    let settled = value(
        kernel.as_ref(),
        "(and (assq 'related (fs-read \"src/store/cache.rs\")) #t)",
    )
    .await;
    let handle = |text: &str| format!("out:{}", content_id(text));
    let (tests, cache) = (handle("use super::Store;\n"), handle("pub struct Cache;\n"));
    assert_eq!(
        (
            read[0].clone(),
            read[1].clone(),
            read[2].as_str().unwrap().lines().last().map(str::to_string),
            settled,
            facts.lock().unwrap().clone(),
        ),
        (
            json!([
                {"path": "src/store/tests.rs", "why": "test", "handle": tests},
                {"path": "src/store/cache.rs", "why": "import", "handle": cache},
            ]),
            json!("use super::Store;\n"),
            Some(format!(
                "[related, paged out (read with (output-read handle)): test src/store/tests.rs {tests} · import src/store/cache.rs {cache}]"
            )),
            Ok(json!(false)),
            vec![
                PrefetchFact {
                    issued: 2,
                    used: 0,
                    unused: 0,
                    skipped: false,
                },
                PrefetchFact {
                    issued: 0,
                    used: 2,
                    unused: 0,
                    skipped: false,
                },
            ],
        )
    );
}

/// A cell's `fs-write` and `fs-edit` show what they changed on its card the
/// way `edit` does (the canonical path, the file's text before and after
/// from line 1), and the reply the cell sees does not carry it. A refused or
/// stale edit shows nothing.
#[tokio::test(flavor = "multi_thread")]
async fn fs_write_and_fs_edit_show_their_change_on_the_card_as_edit_does() {
    let dir = tempfile::tempdir().unwrap();
    let kernel = kernel_over(HostRequestHandlers::new(), dir.path()).await;
    let path = pa_types::platform::canonicalize(dir.path())
        .unwrap()
        .join("new.txt")
        .to_string_lossy()
        .into_owned();
    let diff = |old_str: &str, new_str: &str, start_line| KernelDiffDisplay {
        path: path.clone(),
        old_str: old_str.to_string(),
        new_str: new_str.to_string(),
        start_line: Some(start_line),
    };
    let mut cards = Vec::new();
    for code in [
        r#"(and (assq 'rewrite (fs-write "new.txt" "a\nb\n")) #t)"#,
        r#"(cdr (assq 'created (fs-write "new.txt" "a\nc\n")))"#,
        r#"(cdr (assq 'created (fs-write "new.txt" "a\nc\n")))"#,
        r#"(let ([view (fs-read "new.txt")])
             (and (assq 'rewrite
                        (fs-edit "new.txt" (list '((replace . 1) (text . "A")) '((append . "d")))
                                 (list (cons 'view view))))
                  #t))"#,
        r#"(fs-edit "new.txt" '((replace . "1:aaa") (text . "x")))"#,
        r#"(cdr (assq 'applied (fs-edit "new.txt" '((replace . "1:aaa") (text . "x")) (list (cons 'on-stale 'return)))))"#,
        r#"(fs-write "." "x")"#,
        r#"(cdr (assq 'start-line (fs-edit "new.txt" '((old . "c") (new . "C")))))"#,
    ] {
        let result = kernel
            .execute(
                code,
                KernelExecuteOptions {
                    signal: None,
                    timeout_ms: None,
                    on_stream: None,
                    on_late_sent_agent_message: None,
                    tool_call_id: None,
                },
            )
            .await
            .unwrap();
        cards.push((result.result, result.error.is_some(), result.diffs));
    }
    let shown = |value: &str| Some(value.to_string());
    assert_eq!(
        cards,
        vec![
            (shown("#f"), false, vec![diff("", "a\nb\n", 1)]),
            (shown("#f"), false, vec![diff("a\nb\n", "a\nc\n", 1)]),
            (shown("#f"), false, vec![diff("a\nc\n", "a\nc\n", 1)]),
            (shown("#f"), false, vec![diff("a\nc\n", "A\nc\nd\n", 1)]),
            (None, true, vec![]),
            (shown("#f"), false, vec![]),
            (None, true, vec![]),
            (shown("2"), false, vec![diff("c", "C", 2)]),
        ]
    );
}

/// Each file tool sends its handler the same payload from its keywords as
/// from the options hash they replace.
#[tokio::test(flavor = "multi_thread")]
async fn keywords_send_the_payload_their_options_hash_sent() {
    let dir = tempfile::tempdir().unwrap();
    let received = Arc::new(Mutex::new(Vec::new()));
    let mut handlers = HostRequestHandlers::new();
    for request_type in [
        "fs.read",
        "fs.grep",
        "fs.glob",
        "fs.find",
        "fs.symbol",
        "fs.edit",
    ] {
        let received = Arc::clone(&received);
        handlers.register(
            request_type,
            host_handler(move |payload: HostRequestPayload| {
                received
                    .lock()
                    .unwrap()
                    .push((request_type.to_string(), payload.data));
                async { Ok(json!({ "applied": false, "text": "" })) }
            }),
        );
    }
    let kernel = kernel_over(handlers, dir.path()).await;
    let calls = [
        (
            r#"(fs-read "a.rs" start: 2 end: 3)"#,
            r#"(fs-read "a.rs" '((start . 2) (end . 3)))"#,
        ),
        (
            r#"(fs-grep "x" path: "src" glob: (list "*.rs") case: "smart" context: 2 max-results: 5)"#,
            r#"(fs-grep "x" (list (cons 'path "src") (cons 'glob (list "*.rs")) (cons 'case "smart") (cons 'context 2) (cons 'max-results 5)))"#,
        ),
        (
            r#"(fs-find glob: "**/*.rs" hidden: #t gitignore: #f)"#,
            r#"(fs-find '((glob . "**/*.rs") (hidden . #t) (gitignore . #f)))"#,
        ),
        (
            r#"(fs-find name: "*.md" kind: "file" max-depth: 2)"#,
            r#"(fs-find '((name . "*.md") (kind . "file") (max-depth . 2)))"#,
        ),
        (
            r#"(fs-symbol "parse" max-references: 5)"#,
            r#"(fs-symbol "parse" '((max-references . 5)))"#,
        ),
        (
            r#"(fs-edit "a.rs" '((delete . "1:abc")) on-stale: 'return view: (list (cons 'lines (list "1:abc"))))"#,
            r#"(fs-edit "a.rs" '((delete . "1:abc")) (list (cons 'on-stale 'return) (cons 'view (list (cons 'lines (list "1:abc"))))))"#,
        ),
    ];
    let mut failed = Vec::new();
    for (keywords, hash) in calls {
        for call in [keywords, hash] {
            if let Err(error) = value(kernel.as_ref(), &format!("(begin {call} #t)")).await {
                failed.push(format!("{call}: {error}"));
            }
        }
    }
    let received = received.lock().unwrap().clone();
    let (from_keywords, from_hashes): (Vec<_>, Vec<_>) = received
        .chunks(2)
        .map(|pair| (pair[0].clone(), pair[1].clone()))
        .unzip();
    assert_eq!(
        (failed, received.len(), from_keywords),
        (Vec::<String>::new(), 12, from_hashes)
    );
}
