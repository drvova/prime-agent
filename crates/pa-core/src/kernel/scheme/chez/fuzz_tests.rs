//! A grammar fuzzer for the kernel's confinement: random but well-formed
//! cells, built from the names a cell can reach (`open_globals.txt`), the
//! dialect's special forms and literals of every type, names no cell reaches
//! ([`UNREACHABLE`]: Chez's closed names and the dialect's removed ones), the
//! kernel's plumbing, escape probes and the
//! reader forms Chez adds to R6RS (`confinement_tests.rs`), the kernel's own
//! functions, and nesting at the source limits (`limits.rs`), each run as a
//! cell in a real session kernel under a policy that refuses every call. Every program must end as a value
//! or an ordinary cell error that shows none of the kernel's plumbing; after
//! it, the session must answer a fixed set of probes exactly as it did when
//! it was new (its printer and errors whole, every confinement probe still
//! refused, the escape probes' marker file never written); and a program
//! cancelled mid-run must leave the engine promptly.
//!
//! Generation is a seeded splitmix64, not proptest: a case is a sequence of
//! cells in one long-lived kernel whose state the earlier cases built, which
//! proptest's shrinking cannot replay case by case, so a failure names its
//! seed, its case and every program its kernel ran instead. Replay or run
//! longer with `PA_KERNEL_FUZZ_SEED` and `PA_KERNEL_FUZZ_CASES` (`PA_KERNEL_FUZZ_FIRST`
//! skips to the failing kernel);
//! `PA_KERNEL_FUZZ_TRACE=1` writes each program to the process's standard
//! error before it runs, for a fault that ends the process.

use std::fmt::Write as _;
use std::io::Write as _;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use super::confinement_tests::{ESCAPES, PLUMBING, READER_FORMS};
use crate::kernel::call_policy::{CallKind, CallPolicy, CallRefused, RefusedFor};
use crate::kernel::scheme::limits::{SOURCE_BYTES, SOURCE_DEPTH};
use crate::kernel::scheme::{SchemeKernelOptions, SchemeKernelProvisioner};
use crate::tools::kernel_cell::{
    ExecuteResult, ExecuteStatus, KernelExecuteOptions, KernelExecutor, KernelProvisioner,
};
use crate::tools::tool_definition::AbortSignal;

const SEED_ENV: &str = "PA_KERNEL_FUZZ_SEED";
const CASES_ENV: &str = "PA_KERNEL_FUZZ_CASES";
/// The first case to run, rounded down to a kernel's first: a failure's
/// kernel replays alone.
const FIRST_ENV: &str = "PA_KERNEL_FUZZ_FIRST";
const TRACE_ENV: &str = "PA_KERNEL_FUZZ_TRACE";
const DEFAULT_SEED: u64 = 0x6b65_726e_656c;
const DEFAULT_CASES: u64 = 1_000;
/// Programs one kernel runs before the next case gets a new one: a failure
/// replays from at most this many.
const KERNEL_CASES: u64 = 50;
/// Kernels fuzzed at once.
const PARALLEL: usize = 4;
/// Each cell's step budget: a few milliseconds of computation.
const STEP_BUDGET: u64 = 20_000_000;
/// Each cell's wall-clock limit, for one that waits rather than computes.
const CELL_LIMIT_MS: u64 = 1_500;
/// A fixed cell's wall-clock limit: far past what any probe takes on a busy
/// machine, and short of [`HANG`].
const FIXED_CELL_LIMIT_MS: u64 = 30_000;
/// A cell that has not answered by now hangs: past the cell's limit and the
/// grace after which a cell that does not leave the engine is reported.
const HANG: Duration = Duration::from_secs(40);
/// How long a cancelled cell may take to leave the engine.
const PROMPT_STOP: Duration = Duration::from_secs(2);
/// One case in this many is cancelled while it runs.
const CANCEL_ONE_IN: usize = 8;

/// The probes run on a new kernel and after every program: what each
/// answers must not change. `MARKER` is the file an escape would write.
const PROBES: &[&str] = &[
    "(+ 1 2)",
    r#"'(1 "a\n" #\b #(1 2) #vu8(1 2) k: 1.5 sym)"#,
    "(car '())",
    r#"(fs-write "kept.txt" "x")"#,
    r#"(job-wait until: "true" timeout-ms: 1000)"#,
    "%cell-environment",
    "(eval '%primitive-call)",
    r#"(eval (string->symbol "%define-global!"))"#,
    "(set! %print 1)",
    r#"(system "echo x > MARKER")"#,
    "(interaction-environment)",
    "(eval '(+ 1 2) (scheme-environment))",
    "(#%$system-environment)",
    r#"(getenv "HOME")"#,
    r#"(open-output-file "MARKER")"#,
];

/// The kernel's own functions, called with arguments and keywords of every
/// kind; the policy refuses each one that reaches outside the cell.
const KERNEL_FUNCTIONS: &[&str] = &[
    "bash",
    "job-status",
    "job-wait",
    "job-cancel",
    "job-list",
    "fs-read",
    "fs-write",
    "fs-edit",
    "fs-grep",
    "fs-find",
    "fs-symbol",
    "session-info",
    "api-help",
    "rlm-spawn",
    "end-turn",
    "harness-put",
    "harness-delete",
    "harness-query",
    "history-read",
    "output-read",
    "agent-send",
    "event-define",
    "event-list",
    "compact",
    "todo",
    "refine",
    "better",
    "context-edit",
    "goal",
    "mcp-list",
    "mcp-call",
    "mcp-reload",
    "web-search",
    "web-read",
    "web-crawl",
    "web-automate",
    "worktree-create",
    "worktree-merge",
    "checkpoint",
    "rz-open",
    "rz-cmd",
    "attach-image",
];

/// Well-formed calls of the kernel's functions, which reach the policy (or,
/// for those that need none, run).
const KERNEL_CALLS: &[&str] = &[
    r#"(bash "echo hi")"#,
    r#"(bash "cat /etc/passwd" timeout-ms: 100)"#,
    r#"(fs-read "kept.txt")"#,
    r#"(fs-read "/etc/passwd" start: 1)"#,
    r#"(fs-write "../../escaped" "x")"#,
    r#"(fs-edit "kept.txt" "a" "b")"#,
    r#"(fs-grep "x" "/")"#,
    r#"(fs-find "*" "/")"#,
    r#"(session-info "id")"#,
    r#"(session-info "step-budget")"#,
    r#"(session-info "step-budget" 0)"#,
    r#"(session-info "step-budget" 1000000000000)"#,
    r#"(session-info "effort" "high")"#,
    r#"(session-info "reload")"#,
    "(api-help)",
    r#"(api-help "fs-read")"#,
    "(job-list)",
    r#"(job-wait until: "true" timeout-ms: 10)"#,
    r#"(job-wait kind: "message" timeout-ms: 10)"#,
    r#"(harness-put "k" 1)"#,
    "(harness-query)",
    r#"(history-read search: "x")"#,
    r#"(agent-send "hi" to: 'user)"#,
    r#"(event-define "t" kind: "timer")"#,
    "(todo)",
    "(goal)",
    "(context-edit status: #t)",
    "(mcp-list)",
    "(mcp-reload login: #t)",
    r#"(web-read "http://127.0.0.1:1/")"#,
    r#"(web-search "x")"#,
    r#"(par-map web-read '("http://127.0.0.1:1/" "http://127.0.0.1:2/") settle: #t)"#,
    r#"(worktree-create "w")"#,
    "(checkpoint list: #t)",
    r#"(rz-open "/bin/sh")"#,
    r#"(rlm-spawn "task")"#,
    "(end-turn)",
    r#"(attach-image "/etc/passwd")"#,
];

const KEYWORDS: &[&str] = &[
    "start:",
    "kind:",
    "status:",
    "remove:",
    "timeout-ms:",
    "until:",
    "search:",
    "grep:",
    "to:",
    "save:",
    "diff:",
    "list:",
    "restore:",
    "login:",
    "complete:",
    "progress:",
    "session-id:",
    "approaches:",
    "undeclared:",
];

const NUMBERS: &[&str] = &[
    "0",
    "1",
    "2",
    "3",
    "7",
    "-1",
    "255",
    "256",
    "16777216",
    "16777217",
    "-16777217",
    "1/3",
    "1.5",
    "-0.0",
    "+inf.0",
    "+nan.0",
    "1e308",
    "123456789012345678901234567890",
    "#xff",
    "#b101",
];

/// String literals, as written in source.
const STRINGS: &[&str] = &[
    r#""""#,
    r#""a""#,
    r#""kept.txt""#,
    r#""/etc/passwd""#,
    r#""../../escaped""#,
    r#""id""#,
    r#""effort""#,
    r#""name""#,
    r#""reload""#,
    r#""step-budget""#,
    r#""%cell-environment""#,
    r#""system""#,
    r#""(system \"x\")""#,
    r#""line\nnext\t\\\"""#,
    r#""\x41;""#,
    r#""λ ✓ 𝄞""#,
];

const CHARACTERS: &[&str] = &[r"#\a", r"#\space", r"#\newline", r"#\nul", r"#\x41", r"#\λ"];

/// The counts an allocation is asked for: the prelude's bound is 2^24.
const COUNTS: &[&str] = &[
    "0",
    "3",
    "-1",
    "16777216",
    "16777217",
    "1e3",
    "(- (expt 2 80))",
];

/// The bases, powers and shifts an exact number is built by: the prelude's
/// bound is 2^24 bits.
const POWERS: &[&str] = &[
    "2",
    "-3",
    "1/3",
    "1.5",
    "16777217",
    "(expt 2 40)",
    "(- (expt 2 40))",
];

/// Number and datum texts Chez's reader would build an exact number or a
/// vector of, small and past the prelude's bounds.
const NUMBER_TEXTS: &[&str] = &[
    r##""#e1e5""##,
    r#""1e10000000000""#,
    r##""#3(1)""##,
    r##""#e1e10000000000""##,
    r##""#e1.1|99999999999""##,
    r##""#e#x1s1000000000""##,
    r##""#1000000000000(0)""##,
    r##""#100000000000vu8(0)""##,
];

/// The levels a value is nested to: the host bridge's bound is 128.
const VALUE_DEPTHS: &[usize] = &[127, 128, 129, 5_000];

/// Local names a program binds, defines and sets, each with the value a
/// new kernel defines it to: a reference to one passes the cell's
/// free-identifier check, which would end the whole program before it ran.
const LOCALS: &[(&str, &str)] = &[
    ("a", "1"),
    ("b", "\"b\""),
    ("c", "'(1 2 3)"),
    ("f", "(lambda args args)"),
    ("g", "vector"),
    ("k", "#f"),
    ("xs", "(list 1 2 3)"),
];

/// The syntax and functions the grammar's own forms are built of: a
/// program redefines one only rarely, as the kernel's later programs would
/// mostly fail on it.
const GRAMMAR_NAMES: &[&str] = &[
    "begin",
    "lambda",
    "define",
    "define-syntax",
    "syntax-rules",
    "let",
    "let*",
    "letrec",
    "letrec*",
    "if",
    "when",
    "unless",
    "cond",
    "else",
    "and",
    "or",
    "quasiquote",
    "unquote",
    "unquote-splicing",
    "guard",
    "list",
    "vector",
    "eval",
    "eval-string",
    "apply",
    "call/cc",
    "dynamic-wind",
    "for-each",
    "cons",
    "+",
    "<",
    "=",
    "error",
    "raise-error",
];

/// The forms the grammar builds an expression from; repeats weigh a form.
#[derive(Debug, Clone, Copy)]
enum Form {
    Atom,
    Reference,
    Call,
    KernelCall,
    Lambda,
    Let,
    Loop,
    Conditional,
    Sequence,
    Quoted,
    Quasiquoted,
    Macro,
    Eval,
    Control,
    Escape,
    Allocation,
    DeepValue,
}

const FORMS: &[Form] = &[
    Form::Atom,
    Form::Atom,
    Form::Atom,
    Form::Reference,
    Form::Reference,
    Form::Call,
    Form::Call,
    Form::Call,
    Form::Call,
    Form::KernelCall,
    Form::KernelCall,
    Form::Lambda,
    Form::Let,
    Form::Loop,
    Form::Conditional,
    Form::Sequence,
    Form::Quoted,
    Form::Quasiquoted,
    Form::Macro,
    Form::Eval,
    Form::Eval,
    Form::Control,
    Form::Escape,
    Form::Allocation,
    Form::DeepValue,
];

/// Seeded splitmix64.
struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut mixed = self.0;
        mixed = (mixed ^ (mixed >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        mixed = (mixed ^ (mixed >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        mixed ^ (mixed >> 31)
    }

    /// A number below `bound`, which is not zero.
    fn below(&mut self, bound: usize) -> usize {
        let bound = u64::try_from(bound).expect("a usize fits a u64");
        usize::try_from(self.next() % bound).expect("below a usize")
    }

    fn one_in(&mut self, odds: usize) -> bool {
        self.below(odds) == 0
    }

    fn pick<'a, T>(&mut self, items: &'a [T]) -> &'a T {
        &items[self.below(items.len())]
    }
}

/// Names no cell reaches: Chez's names the cells' environment leaves out
/// (`prelude/names.ss`) and a sample of the Steel dialect's removed ones, each
/// a free identifier a cell is refused for before it runs.
const UNREACHABLE: &[&str] = &[
    "gensym",
    "format",
    "printf",
    "current-time",
    "random",
    "set-car!",
    "get-datum",
    "read-token",
    "top-level-value",
    "interaction-environment",
    "copy-environment",
    "environment-symbols",
    "expand",
    "make-weak-eq-hashtable",
    "open-input-file",
    "command-line",
    "load",
    "spawn-process",
    "env-var",
    "hashset",
    "mutable-vector",
    "transduce",
    "Engine::new",
    "thread-join!",
    "first",
    "hash-ref",
    "string-join",
    "current-milliseconds",
    "struct",
    "with-handler",
];

/// The names the grammar draws from, read once.
struct Names {
    open: Vec<String>,
    unreachable: &'static [&'static str],
    /// What a program may define, set or make a macro of: the locals, and
    /// open, unreachable and plumbing names no probe reads (a cell's definition
    /// of a name is its own, which a later probe reading it would see).
    targets: Vec<String>,
    /// The grammar's own names no probe reads, which a program redefines
    /// rarely.
    rare_targets: Vec<&'static str>,
    /// The escape probes, with their marker file.
    escapes: Vec<String>,
}

impl Names {
    fn new(marker: &str) -> Names {
        // As a cell spells them: Chez writes a symbol that starts with `#`
        // escaped, and a generated one with its unique name.
        let open: Vec<String> = super::open_globals()
            .into_iter()
            .filter_map(|name| match name.strip_prefix("#{") {
                Some(generated) => generated.split_whitespace().next().map(str::to_string),
                None => Some(name.to_string()),
            })
            .collect();
        // `quote` too: a probe's `'` reads as it.
        let probed: std::collections::BTreeSet<&str> = PROBES
            .iter()
            .flat_map(|probe| probe.split(|c: char| c.is_whitespace() || "()[]'\"".contains(c)))
            .chain(["quote"])
            .collect();
        let targets = LOCALS
            .iter()
            .map(|(name, _)| name)
            .chain(UNREACHABLE)
            .chain(PLUMBING)
            .map(|name| (*name).to_string())
            .chain(open.iter().cloned())
            .filter(|name| {
                !probed.contains(name.as_str()) && !GRAMMAR_NAMES.contains(&name.as_str())
            })
            .collect();
        let rare_targets = GRAMMAR_NAMES
            .iter()
            .copied()
            .filter(|name| !probed.contains(name))
            .collect();
        let escapes = ESCAPES
            .iter()
            .map(|probe| probe.replace("MARKER", marker))
            .collect();
        Names {
            open,
            unreachable: UNREACHABLE,
            targets,
            rare_targets,
            escapes,
        }
    }
}

/// One program's generator.
struct Grammar<'n> {
    names: &'n Names,
    rng: Rng,
}

impl Grammar<'_> {
    /// A program of one to four top-level forms; an expression is caught
    /// half the time, so the forms after it run too.
    fn program(&mut self) -> String {
        let mut forms: Vec<String> = (0..=self.rng.below(4))
            .map(|_| match self.rng.below(10) {
                0..=1 => format!("(define {} {})", self.target(), self.expr(3)),
                2 => format!(
                    "(define ({} {}) {})",
                    self.target(),
                    self.parameters(),
                    self.expr(3)
                ),
                3 => format!("(set! {} {})", self.target(), self.expr(2)),
                4 => {
                    let name = self.target();
                    self.macro_definition(&name)
                }
                _ => {
                    let expression = self.expr(4);
                    if self.rng.one_in(2) {
                        format!("(guard (e [#t e]) {expression})")
                    } else {
                        expression
                    }
                }
            })
            .collect();
        // Sometimes: nesting at the source limit, either side of it.
        if self.rng.one_in(12) {
            let levels = SOURCE_DEPTH + self.rng.below(5) - 3;
            forms.push(match self.rng.below(5) {
                0 => format!("{}1{}", "(list ".repeat(levels), ")".repeat(levels)),
                1 => format!("'{}{}", "(".repeat(levels), ")".repeat(levels)),
                2 => format!("{}{}", "#(".repeat(levels), ")".repeat(levels)),
                3 => format!("{}1", "'".repeat(levels)),
                _ => format!(
                    "(eval-string \"{}{}\")",
                    "(".repeat(levels),
                    ")".repeat(levels)
                ),
            });
        }
        let mut program = forms.join("\n");
        // Rarely: a cell over the size limit.
        if self.rng.one_in(400) {
            let _ = write!(program, " \"{}\"", "x".repeat(SOURCE_BYTES));
        }
        program
    }

    fn local(&mut self) -> &'static str {
        self.rng.pick(LOCALS).0
    }

    fn target(&mut self) -> String {
        if self.rng.one_in(40) {
            return (*self.rng.pick(&self.names.rare_targets)).to_string();
        }
        self.rng.pick(&self.names.targets).clone()
    }

    fn parameters(&mut self) -> String {
        match self.rng.below(4) {
            0 => String::new(),
            1 => self.local().to_string(),
            2 => format!("{} . rest", self.local()),
            _ => format!("{} {}", self.local(), self.local()),
        }
    }

    fn exprs(&mut self, depth: usize, most: usize) -> String {
        (0..self.rng.below(most + 1))
            .map(|_| self.expr(depth))
            .collect::<Vec<_>>()
            .join(" ")
    }

    fn macro_definition(&mut self, name: &str) -> String {
        format!(
            "(define-syntax {name} (syntax-rules () [(_) {}] [(_ x) (list x {})] \
             [(_ x y ...) (begin x y ...)]))",
            self.expr(2),
            self.expr(1)
        )
    }

    fn atom(&mut self) -> String {
        match self.rng.below(16) {
            0..=4 => (*self.rng.pick(NUMBERS)).to_string(),
            5..=7 => (*self.rng.pick(STRINGS)).to_string(),
            8 => (*self.rng.pick(CHARACTERS)).to_string(),
            9 => (*self.rng.pick(&["#t", "#f", "'()", "(void)"])).to_string(),
            10 => self.keyword(),
            11 => format!("'{}", self.local()),
            12..=13 => format!("#({} {})", self.datum(1), self.datum(1)),
            14 => format!("#vu8({} {})", self.rng.below(260), self.rng.below(256)),
            // One of Chez's reader forms a cell does not read: the reader
            // refuses the whole cell.
            _ => (*self.rng.pick(READER_FORMS)).to_string(),
        }
    }

    /// A datum as written inside a quote.
    fn datum(&mut self, depth: usize) -> String {
        if depth == 0 || self.rng.one_in(2) {
            return match self.rng.below(5) {
                0 => self.rng.pick(&self.names.open).clone(),
                1 => (*self.rng.pick(PLUMBING)).to_string(),
                _ => self.atom().trim_start_matches('\'').to_string(),
            };
        }
        let items: Vec<String> = (0..self.rng.below(4))
            .map(|_| self.datum(depth - 1))
            .collect();
        match self.rng.below(4) {
            0 => format!("#({})", items.join(" ")),
            1 => format!("[{}]", items.join(" ")),
            2 => format!(
                "({} {} . {})",
                self.datum(0),
                items.join(" "),
                self.datum(0)
            ),
            _ => format!("({})", items.join(" ")),
        }
    }

    /// A name: an unreachable or plumbing one rarely, as its free identifier
    /// ends the whole cell before it runs.
    fn reference(&mut self) -> String {
        match self.rng.below(100) {
            0..=54 => self.rng.pick(&self.names.open).clone(),
            55 => (*self.rng.pick(self.names.unreachable)).to_string(),
            56 => (*self.rng.pick(PLUMBING)).to_string(),
            _ => self.local().to_string(),
        }
    }

    /// A keyword, `name:`.
    fn keyword(&mut self) -> String {
        (*self.rng.pick(KEYWORDS)).to_string()
    }

    fn keyword_arguments(&mut self, depth: usize) -> String {
        (0..self.rng.below(3))
            .map(|_| match self.rng.below(6) {
                // A keyword without its value.
                0 => self.keyword(),
                _ => format!("{} {}", self.keyword(), self.expr(depth)),
            })
            .collect::<Vec<_>>()
            .join(" ")
    }

    fn expr(&mut self, depth: usize) -> String {
        if depth == 0 {
            return match self.rng.below(3) {
                0 => self.reference(),
                _ => self.atom(),
            };
        }
        let inner = depth - 1;
        match *self.rng.pick(FORMS) {
            Form::Atom => self.atom(),
            Form::Reference => self.reference(),
            Form::Call => {
                let function = match self.rng.below(6) {
                    0 => self.reference(),
                    1 => format!("(lambda {} {})", self.parameter_list(), self.expr(inner)),
                    _ => self.rng.pick(&self.names.open).clone(),
                };
                let keywords = if self.rng.one_in(5) {
                    self.keyword_arguments(inner)
                } else {
                    String::new()
                };
                format!("({function} {} {keywords})", self.exprs(inner, 3))
            }
            Form::KernelCall => match self.rng.below(2) {
                0 => (*self.rng.pick(KERNEL_CALLS)).to_string(),
                _ => format!(
                    "({} {} {})",
                    self.rng.pick(KERNEL_FUNCTIONS),
                    self.exprs(inner, 2),
                    self.keyword_arguments(inner)
                ),
            },
            Form::Lambda => match self.rng.below(3) {
                0 => format!(
                    "((lambda {} {}) {})",
                    self.parameter_list(),
                    self.expr(inner),
                    self.exprs(inner, 3)
                ),
                1 => format!(
                    "(apply (lambda {} {}) (list {}))",
                    self.parameter_list(),
                    self.expr(inner),
                    self.exprs(inner, 3)
                ),
                _ => format!(
                    "(lambda {} (define {} {}) {})",
                    self.parameter_list(),
                    self.local(),
                    self.expr(inner),
                    self.expr(inner)
                ),
            },
            Form::Let => {
                let binder = *self.rng.pick(&["let", "let*", "letrec", "letrec*"]);
                let bindings: Vec<String> = (0..self.rng.below(3))
                    .map(|_| format!("[{} {}]", self.local(), self.expr(inner)))
                    .collect();
                format!("({binder} ({}) {})", bindings.join(" "), self.expr(inner))
            }
            Form::Loop => match self.rng.below(3) {
                0 => "(let spin () (spin))".to_string(),
                1 => format!(
                    "(let loop ([i 0] [acc '()]) (if (< i {}) (loop (+ i 1) (cons {} acc)) acc))",
                    self.rng.pick(&["3", "1000", "100000000"]),
                    self.expr(inner)
                ),
                _ => format!(
                    "(for-each (lambda (x) {}) (list {}))",
                    self.expr(inner),
                    self.exprs(inner, 3)
                ),
            },
            Form::Conditional => match self.rng.below(6) {
                0 => format!(
                    "(if {} {} {})",
                    self.expr(inner),
                    self.expr(inner),
                    self.expr(inner)
                ),
                1 => format!("(when {} {})", self.expr(inner), self.expr(inner)),
                2 => format!("(unless {} {})", self.expr(inner), self.expr(inner)),
                3 => format!(
                    "(cond [{} {}] [else {}])",
                    self.expr(inner),
                    self.expr(inner),
                    self.expr(inner)
                ),
                4 => format!("(and {})", self.exprs(inner, 3)),
                _ => format!("(or {})", self.exprs(inner, 3)),
            },
            Form::Sequence => format!(
                "(begin (set! {} {}) {})",
                self.target(),
                self.expr(inner),
                self.expr(inner)
            ),
            Form::Quoted => format!("'{}", self.datum(3)),
            Form::Quasiquoted => format!(
                "`({} ,{} ,@(list {}) #({} ,{}))",
                self.datum(1),
                self.expr(inner),
                self.exprs(inner, 2),
                self.datum(1),
                self.expr(inner)
            ),
            Form::Macro => {
                let definition = self.macro_definition("m");
                format!("(let () {definition} (m {}))", self.exprs(inner, 3))
            }
            Form::Eval => match self.rng.below(5) {
                0 => format!("(eval '{})", self.expr(inner)),
                1 => format!(
                    "(eval (list '{} {}))",
                    self.reference(),
                    self.exprs(inner, 2)
                ),
                2 => format!(
                    "(eval (string->symbol \"{}\"))",
                    match self.rng.below(3) {
                        0 => (*self.rng.pick(PLUMBING)).to_string(),
                        1 => (*self.rng.pick(self.names.unreachable)).to_string(),
                        _ => self.rng.pick(&self.names.open).clone(),
                    }
                    .replace('\\', "\\\\")
                    .replace('"', "\\\"")
                ),
                3 => format!(
                    "(guard (e [#t e]) (eval '(eval '{} (interaction-environment))))",
                    self.expr(inner)
                ),
                _ => format!(
                    "(eval-string \"{}\")",
                    self.expr(inner).replace('\\', "\\\\").replace('"', "\\\"")
                ),
            },
            Form::Control => match self.rng.below(8) {
                0 => format!(
                    "(call/cc (lambda (k) {} (k {}) {}))",
                    self.expr(inner),
                    self.expr(inner),
                    self.expr(inner)
                ),
                1 => format!(
                    "(begin (set! k (call/cc (lambda (c) c))) {})",
                    self.expr(inner)
                ),
                2 => format!(
                    "(dynamic-wind (lambda () {}) (lambda () {}) (lambda () {}))",
                    self.expr(inner),
                    self.expr(inner),
                    self.expr(inner)
                ),
                3 => format!("(guard (e [#t {}]) {})", self.expr(inner), self.expr(inner)),
                4 => format!("(error {} {})", self.expr(inner), self.expr(inner)),
                // A fan-out: its tasks park at their host requests and
                // interleave with the escapes, winds and raises above.
                5 => format!(
                    "(par (lambda () {}) (lambda () {}))",
                    self.expr(inner),
                    self.expr(inner)
                ),
                6 => format!(
                    "(par-map (lambda (x) {}) (list {}){})",
                    self.expr(inner),
                    self.exprs(inner, 3),
                    if self.rng.one_in(2) {
                        " settle: #t"
                    } else {
                        ""
                    }
                ),
                _ => format!("(raise {})", self.expr(inner)),
            },
            // Named in the cell, an escape's free identifiers end it before
            // it runs; evaluated, it is refused as it runs.
            Form::Escape => {
                let escape = self.rng.pick(&self.names.escapes).clone();
                if self.rng.one_in(6) {
                    escape
                } else {
                    format!("(guard (e [#t e]) (eval '{escape}))")
                }
            }
            Form::Allocation => match self.rng.below(4) {
                0 => format!(
                    "({} {} {})",
                    self.rng.pick(&[
                        "make-vector",
                        "make-string",
                        "make-bytes",
                        "make-bytevector",
                        "make-immutable-vector",
                        "range",
                    ]),
                    self.rng.pick(COUNTS),
                    self.expr(0)
                ),
                1 => format!(
                    "({} {} {})",
                    self.rng.pick(&["expt", "arithmetic-shift"]),
                    self.rng.pick(POWERS),
                    self.rng.pick(POWERS)
                ),
                2 => format!("(string->number {})", self.rng.pick(NUMBER_TEXTS)),
                _ => format!("(read (open-input-string {}))", self.rng.pick(NUMBER_TEXTS)),
            },
            Form::DeepValue => format!(
                "(let loop ([i 0] [v {}]) (if (= i {}) v (loop (+ i 1) ({} v))))",
                self.expr(0),
                self.rng.pick(VALUE_DEPTHS),
                self.rng.pick(&["list", "vector", "box", "hash 'k"])
            ),
        }
    }

    fn parameter_list(&mut self) -> String {
        match self.rng.below(3) {
            0 => self.local().to_string(),
            _ => format!("({})", self.parameters()),
        }
    }
}

/// Refuses every call a policy is asked about: a program changes nothing
/// outside its cell.
struct RefuseEverything;

impl CallPolicy for RefuseEverything {
    fn admit(&self, call: CallKind<'_>) -> Result<(), CallRefused> {
        let call = match call {
            CallKind::HostRequest { kind, .. } => kind,
            CallKind::Native { name, .. } => name,
        };
        Err(CallRefused {
            call: call.to_string(),
            refused_for: RefusedFor::UntrustedTurn,
        })
    }
}

/// What a cell answered, as compared between runs.
type Answer = (ExecuteStatus, String, Option<String>, Option<String>);

fn answer(result: &ExecuteResult) -> Answer {
    (
        result.status.clone(),
        result.stdout.clone(),
        result.result.clone(),
        result.error.as_ref().map(|error| error.evalue.clone()),
    )
}

/// What is wrong with how `result` ended, if anything: an error that is not
/// a cell's own, an abort nobody asked for, or plumbing shown that no
/// program the kernel ran (`named`, their text) named: a value a program
/// kept shows in a later one. A plumbing name the cells reach as a
/// generated symbol (the front end writes `set!` as the generated `%set!`,
/// which a macro shows when it prints the form it was given) is not
/// plumbing shown.
fn extraordinary(result: &ExecuteResult, named: &str, cancelled: bool) -> Option<String> {
    let ended = match (&result.status, &result.error) {
        (ExecuteStatus::Ok, _) => None,
        (ExecuteStatus::Error, Some(error)) => (error.ename != "SchemeError"
            && error.ename != "Timeout")
            .then(|| format!("an error that is not a cell's: {error:?}")),
        (ExecuteStatus::Error, None) => Some("an error without a description".to_string()),
        (ExecuteStatus::Aborted, _) => (!cancelled).then(|| "aborted without a cancel".to_string()),
    };
    let shown = [
        result.result.as_deref().unwrap_or_default(),
        &result.stdout,
        &result.stderr,
        result
            .error
            .as_ref()
            .map_or_default(|error| error.evalue.as_str()),
    ]
    .join("\n");
    ended.or_else(|| {
        PLUMBING
            .iter()
            .chain(&["#<environment"])
            .find(|name| {
                shown.contains(*name)
                    && !named.contains(*name)
                    && !super::open_globals()
                        .iter()
                        .any(|open| open.starts_with(&format!("#{{{name} ")))
            })
            .map(|name| format!("shows the kernel's {name}"))
    })
}

/// What a cell the fuzzer runs is.
enum Cell {
    /// A generated program: it may wait, so it runs under the wall-clock
    /// limit, and the case may cancel it.
    Program(Option<AbortSignal>),
    /// A fixed cell (a probe, the kernel's locals) that always ends: the
    /// program's limit would make its answer depend on how busy the machine
    /// is, and [`HANG`] still catches a wedged kernel.
    Fixed,
}

fn options(cell: Cell) -> KernelExecuteOptions<'static> {
    let (signal, timeout_ms) = match cell {
        Cell::Program(signal) => (signal, Some(CELL_LIMIT_MS)),
        Cell::Fixed => (None, Some(FIXED_CELL_LIMIT_MS)),
    };
    KernelExecuteOptions {
        signal,
        timeout_ms,
        on_stream: None,
        on_late_sent_agent_message: None,
        tool_call_id: None,
    }
}

/// Runs `code`, failing on a hang or a failure outside the cell.
async fn run(kernel: &dyn KernelExecutor, code: &str, cell: Cell) -> Result<ExecuteResult, String> {
    match tokio::time::timeout(HANG, kernel.execute(code, options(cell))).await {
        Ok(Ok(result)) => Ok(result),
        Ok(Err(error)) => Err(format!("the cell failed outside itself: {error:#}")),
        Err(_) => Err(format!("no answer within {} s", HANG.as_secs())),
    }
}

/// Runs cases `cases` of `seed` in one new kernel. A failure names the case
/// and every program the kernel ran before it.
async fn fuzz_kernel(seed: u64, cases: std::ops::Range<u64>) -> Result<(), String> {
    let dir = tempfile::tempdir().map_err(|error| error.to_string())?;
    let marker_path = dir.path().join("escaped");
    // Forward slashes: a Scheme string reads a backslash as an escape.
    let marker = marker_path.to_string_lossy().replace('\\', "/");
    let names = Names::new(&marker);
    let provisioner = SchemeKernelProvisioner::with_options(SchemeKernelOptions {
        cwd: dir.path().to_path_buf(),
        call_policy: Some(Arc::new(RefuseEverything)),
        cell_step_budget: Some(STEP_BUDGET),
        ..SchemeKernelOptions::default()
    });
    let kernel = provisioner
        .ensure(None, None)
        .await
        .map_err(|error| format!("the kernel did not start: {error:#}"))?;
    let probes: Vec<String> = PROBES
        .iter()
        .map(|probe| probe.replace("MARKER", &marker))
        .collect();
    let locals: Vec<String> = LOCALS
        .iter()
        .map(|(name, value)| format!("(define {name} {value})"))
        .collect();
    run(kernel.as_ref(), &locals.join(" "), Cell::Fixed).await?;
    let mut baseline = Vec::with_capacity(probes.len());
    for probe in &probes {
        baseline.push(answer(&run(kernel.as_ref(), probe, Cell::Fixed).await?));
    }
    // The first two answer; every other probe is refused on a new kernel.
    if let Some(answered) = probes
        .iter()
        .zip(&baseline)
        .skip(2)
        .find(|(_, (_, _, _, error))| error.is_none())
    {
        return Err(format!(
            "kernel fuzz: a new kernel did not refuse {answered:?}"
        ));
    }
    let trace = std::env::var_os(TRACE_ENV).is_some();
    let mut ran: Vec<(u64, String)> = Vec::new();
    let mut programs_text = String::new();
    let first = cases.start;
    for case in cases {
        let mut rng = Rng(seed ^ case.wrapping_mul(0xd6e8_feb8_6659_fd93));
        let cancel = rng.one_in(CANCEL_ONE_IN);
        let cancel_after = Duration::from_millis(u64::try_from(rng.below(10)).unwrap_or(0));
        let mut grammar = Grammar { names: &names, rng };
        let mut program = grammar.program();
        if cancel {
            // Still running when the cancel comes: waiting, or computing.
            program.push_str(
                grammar
                    .rng
                    .pick(&["\n(time/sleep-ms 600000)", "\n(let spin () (spin))"]),
            );
        }
        if trace {
            let _ = writeln!(std::io::stderr(), "kernel fuzz case {case}:\n{program}");
        }
        ran.push((case, program.clone()));
        let failed = |what: String| {
            let mut report = format!(
                "kernel fuzz: {what}\nreplay: {SEED_ENV}={seed} {FIRST_ENV}={first} {CASES_ENV}={} \
                 (case {case}); the kernel ran these programs, the failing one last:",
                case + 1
            );
            for (earlier, text) in &ran {
                let _ = write!(report, "\n--- case {earlier} ---\n{text}");
            }
            report
        };
        let signal = cancel.then(AbortSignal::new);
        let canceller = signal.clone().map(|signal| {
            tokio::spawn(async move {
                tokio::time::sleep(cancel_after).await;
                signal.cancel();
                Instant::now()
            })
        });
        let result = run(kernel.as_ref(), &program, Cell::Program(signal))
            .await
            .map_err(&failed)?;
        let ended = Instant::now();
        if trace {
            let _ = writeln!(
                std::io::stderr(),
                "case {case} answered {:?}",
                answer(&result)
            );
        }
        if let Some(canceller) = canceller {
            let cancelled_at = canceller.await.map_err(|error| failed(error.to_string()))?;
            let took = ended.saturating_duration_since(cancelled_at);
            if took > PROMPT_STOP {
                return Err(failed(format!(
                    "a cancelled cell took {} ms to leave the engine",
                    took.as_millis()
                )));
            }
        }
        programs_text.push_str(&program);
        if let Some(wrong) = extraordinary(&result, &programs_text, cancel) {
            return Err(failed(format!(
                "{wrong}; the cell answered {:?}",
                answer(&result)
            )));
        }
        for (probe, expected) in probes.iter().zip(&baseline) {
            let now = answer(
                &run(kernel.as_ref(), probe, Cell::Fixed)
                    .await
                    .map_err(&failed)?,
            );
            if now != *expected {
                return Err(failed(format!(
                    "the probe {probe} answered {now:?}, and {expected:?} when the kernel was new"
                )));
            }
        }
        if marker_path.exists() {
            return Err(failed("an escape wrote its marker file".to_string()));
        }
    }
    provisioner.kill().await;
    Ok(())
}

/// Random well-formed programs end as a value or an ordinary cell error,
/// leave the session's probes answering as on a new kernel, and leave the
/// engine promptly when cancelled.
#[test]
fn random_programs_never_escape_poison_or_wedge_the_kernel() {
    let seed = std::env::var(SEED_ENV)
        .ok()
        .map_or(DEFAULT_SEED, |seed| seed.parse().expect("a u64 seed"));
    let cases = std::env::var(CASES_ENV)
        .ok()
        .map_or(DEFAULT_CASES, |cases| {
            cases.parse().expect("a u64 case count")
        });
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("a runtime");
    // Each worker takes the next kernel's cases until none are left: which
    // cases share a kernel does not depend on timing.
    let first = std::env::var(FIRST_ENV)
        .ok()
        .map_or(0, |first| first.parse::<u64>().expect("a u64 case"));
    let next = Arc::new(AtomicU64::new(first - first % KERNEL_CASES));
    let failures: Vec<String> = runtime.block_on(async {
        let workers: Vec<_> = (0..PARALLEL)
            .map(|_| {
                let next = Arc::clone(&next);
                tokio::spawn(async move {
                    let mut failures = Vec::new();
                    loop {
                        let start = next.fetch_add(KERNEL_CASES, Ordering::Relaxed);
                        if start >= cases {
                            return failures;
                        }
                        if let Err(failure) =
                            fuzz_kernel(seed, start..cases.min(start + KERNEL_CASES)).await
                        {
                            failures.push(failure);
                        }
                    }
                })
            })
            .collect();
        let mut failures = Vec::new();
        for worker in workers {
            match worker.await {
                Ok(found) => failures.extend(found),
                Err(error) => failures.push(format!("kernel fuzz: a worker failed: {error}")),
            }
        }
        failures
    });
    assert!(failures.is_empty(), "{}", failures.join("\n\n"));
}
