//! Limits on what one cell can cost the process that hosts its session.
//!
//! A process that hosts many sessions dies whole when one thread runs off
//! the end of its stack or the allocator is refused memory: neither is a
//! panic, so neither can be contained after the fact. What this module does
//! about it:
//!
//! - **A known, large stack.** A session's cells run on a thread of its own
//!   ([`cell_stack_bytes`], 1 GiB where the system grants it), so the depth
//!   limits are what a cell meets first, never the end of the stack. The
//!   stack is address space; only the pages a cell touches are memory.
//! - **Depth is refused first** wherever source enters something that
//!   recurses: a cell's source is refused when it nests deeper than
//!   [`SOURCE_DEPTH`] ([`source_refusal`]), before the kernel sees it, and
//!   every text the kernel reads (a cell's, `eval-string`'s, what a cell's
//!   `read` takes) is refused at that depth by the reader's refusal pass,
//!   which counts Chez's own tokens, before Chez's recursive reader reads
//!   it (`chez/prelude/read.ss`).
//! - **Size is refused first** for a cell's source ([`SOURCE_BYTES`]).
//! - **Computation is budgeted** per cell ([`DEFAULT_CELL_STEP_BUDGET`]): a
//!   cell that takes more steps of Scheme computation than its session's
//!   budget is stopped, keeping what it printed (`pa_chez::StepBudget`). Time
//!   a cell waits in a kernel function takes no steps.
//!
//! The limits on values are the compatibility prelude's
//! (`chez/prelude/checks.ss` and `json.ss`): a builtin that allocates by a
//! count refuses one over 2^24 or a negative one, one that would build an
//! exact number over 2^24 bits refuses it (`expt`, `arithmetic-shift`, and
//! `string->number` and `read` on an exact exponent, `read` also on a
//! vector's written length), and a value crosses to the host as JSON only up
//! to 128 levels deep and with finite numbers. Nothing bounds the total memory
//! a cell's values take.

use std::sync::OnceLock;

/// The deepest nesting of brackets and quotes in source text handed to the
/// reader and the front end, which recurse once per level (the prelude's
/// `%source-depth`, `chez/prelude/checks.ss`).
pub(super) const SOURCE_DEPTH: usize = 1_000;

/// The longest source one cell may be.
pub(super) const SOURCE_BYTES: usize = 1 << 20;

/// The steps of Scheme computation one cell may take when the session sets
/// no budget of its own. A step is a tick of Chez's timer, about one
/// procedure call or loop iteration: a tight loop takes about a billion a
/// second and code that allocates far fewer (the collector's time takes
/// none), so this is several minutes of pure computation at the least.
pub(super) const DEFAULT_CELL_STEP_BUDGET: u64 = 500_000_000_000;

/// The limit a step budget of `steps` holds: `0` is no budget.
pub(super) fn step_limit(steps: u64) -> u64 {
    match steps {
        0 => u64::MAX,
        steps => steps,
    }
}

/// The stacks tried for a cell's thread, largest first. They are address
/// space: only the pages a cell touches become memory, and the thread's end
/// returns them.
const STACKS: [usize; 5] = [1 << 30, 1 << 29, 1 << 28, 1 << 27, 1 << 26];

/// The stack a cell's thread gets: the largest of [`STACKS`] the system
/// grants a thread, found once.
pub(super) fn cell_stack_bytes() -> usize {
    static GRANTED: OnceLock<usize> = OnceLock::new();
    *GRANTED.get_or_init(|| {
        STACKS
            .into_iter()
            .find(|bytes| {
                std::thread::Builder::new()
                    .name("scheme-stack-probe".to_string())
                    .stack_size(*bytes)
                    .spawn(|| ())
                    .is_ok_and(|probe| probe.join().is_ok())
            })
            // No thread at all: the cell's own spawn reports it.
            .unwrap_or(STACKS[STACKS.len() - 1])
    })
}

/// Why `source` may not be read or compiled, when it may not: it is nested
/// deeper than [`SOURCE_DEPTH`]. A quote counts as the level it adds. The
/// scan reads brackets, strings, comments and character literals as Chez's
/// lexer does (a `;` comment ends at any of its line endings, `#;` is a
/// datum comment, braces delimit nothing); where it cannot tell, it counts
/// more, never less.
pub(super) fn source_refusal(source: &str) -> Option<String> {
    // What each open bracket added: itself and the quotes before it.
    let mut open: Vec<usize> = Vec::new();
    let (mut depth, mut quotes) = (0_usize, 0_usize);
    let mut letters = source.chars().peekable();
    while let Some(letter) = letters.next() {
        match letter {
            '(' | '[' => {
                open.push(1 + quotes);
                depth += 1 + quotes;
                quotes = 0;
            }
            ')' | ']' => depth -= open.pop().unwrap_or(0),
            '\'' | '`' | ',' => quotes += 1,
            '"' => {
                quotes = 0;
                while let Some(inside) = letters.next() {
                    match inside {
                        '\\' => {
                            letters.next();
                        }
                        '"' => break,
                        _ => {}
                    }
                }
            }
            ';' => {
                letters
                    .by_ref()
                    .find(|inside| matches!(inside, '\n' | '\r' | '\u{85}' | '\u{2028}'));
            }
            '#' if letters.peek() == Some(&';') => {
                // A datum comment: the datum after it is read, and nests.
                letters.next();
                quotes += 1;
            }
            '#' if letters.peek() == Some(&'\\') => {
                // A character literal: `#\(` opens nothing.
                quotes = 0;
                letters.next();
                letters.next();
            }
            '#' if letters.peek() == Some(&'|') => {
                let mut last = ' ';
                letters.by_ref().find(|inside| {
                    let ends = last == '|' && *inside == '#';
                    last = *inside;
                    ends
                });
            }
            space if space.is_whitespace() => {}
            _ => quotes = 0,
        }
        if depth + quotes > SOURCE_DEPTH {
            return Some(format!(
                "the code is nested deeper than {SOURCE_DEPTH} levels, which the kernel does not \
                 compile: build a deeply nested value with a loop instead of writing it out"
            ));
        }
    }
    None
}

/// Set to `1` in a session's environment, a debug build's kernel gets
/// `(test-block marker)`: one native call that nothing interrupts. It
/// writes the file `marker` once it is inside the call and returns when the
/// file is gone, so a test that has seen the marker knows the cell is past
/// every interrupt, and the call lasts until the test lets it go (or its
/// process ends). It exists for the tests of the stuck-cell path, which need
/// a host call that ignores its cell's stop; no kernel function does any
/// more. Release builds do not have it.
#[cfg(debug_assertions)]
pub(super) const BLOCKING_SEAM_ENV: &str = "PRIME_AGENT_TEST_BLOCKING_CELL_SEAM";

/// Debug builds only: a session whose launch environment sets this to `1`
/// gives its cells `(test-host-request type payload)`.
#[cfg(debug_assertions)]
pub(super) const HOST_REQUEST_SEAM_ENV: &str = "PRIME_AGENT_TEST_HOST_REQUEST_SEAM";

#[cfg(test)]
mod tests;
