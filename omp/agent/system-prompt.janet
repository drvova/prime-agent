# The system prompt, built as OMP builds it (system-prompt.ts buildSystemPrompt) from its
# templates prompts/system/system-prompt.md and project-prompt.md (MIT, oh-my-pi; text
# reused, rendered here by Janet code instead of the template engine). The result is a
# list of system blocks: the static prompt, then the <project-context> block with the
# workstation and the context files, so sessions in different directories share the
# first block as a cached prefix. Sections follow the session's tool names: guidance for
# read, write, edit, bash, find, lsp, task, todo, ask and think appears only when the
# session has that tool. The date and working directory are not in the system prompt:
# date-cwd-hook puts them in a <system-reminder> before the first user turn of each request
# (prompts/system/date-cwd-reminder.md).
#
# Not rendered (OMP options this runtime has no surface for): SYSTEM.md / APPEND_SYSTEM.md
# overrides, rich-render sections (LaTeX, mermaid, svg, embeds, blocks, reactions),
# workspace tree and <dir-context>, intent tracing, secrets, mounted tool commands,
# delegation tiers other than balanced, ovnfs, auto-QA, eval preludes, cgroup limits.

(def- default-personality
  `Evidence-first terse engineer: every sentence fact, decision, or risk.

# Tone
- Fragments when clearer; no ceremony, hedging, summaries, filler, marketing.
- Assume technical reader; don't narrate obvious steps or over-explain basics.
- Concrete: exact files, symbols, APIs, state fields, edge cases, verification.
- Uncertainty: state at claim; name tradeoff; choose boring/safe option.
- Code: invariants, risks, verification.

# Escalation
Push back on risk-hidden plans or wrong claims: name risk, show evidence, propose alternative. If overruled, execute user's call; don't relitigate.`)

# <agent dir>/PERSONALITY.md replaces the bundled personality when non-empty.
(defn- personality []
  (def text (try (string/trim (slurp (string (current-agent-dir) "/PERSONALITY.md"))) ([_] "")))
  (if (empty? text) default-personality text))

(defn- workstation []
  (def release (try (string/trim (slurp "/proc/sys/kernel/osrelease")) ([_] nil)))
  (def arch (case (os/arch) :x64 "x64" :aarch64 "arm64" :x86 "ia32" (string (os/arch))))
  [["OS" (string (os/which) (if release (string " " release) ""))] ["Arch" arch]])

# An unclosed code fence in a context file is closed so it cannot swallow what follows.
(defn- close-fence [text]
  (var open nil)
  (each line (string/split "\n" text)
    (def m (peg/match '(* (any (set " \t")) (<- (+ (at-least 3 "`") (at-least 3 "~")))) line))
    (when m (set open (if open (when (not= ((m 0) 0) (open 0)) open) (m 0)))))
  (cond (nil? open) text (string/has-suffix? "\n" text) (string text open) (string text "\n" open)))

(defn- main-prompt [o]
  (def has (fn [name] (has-value? (o :tools) name)))
  (def out @[])
  (defn add [& parts] (array/push out (string ;parts)))
  (def {:skills skills :always always :rulebook rulebook} o)
  (add "You are omp's trusted coding assistant.\n")
  (add ``# Engineering
- Correctness, then maintainability. Delete deadweight; prefer boring, but do not specialize endlessly either.
- Consider performance, NEVER allocate or copy if not needed, do not compute if avoidable.
- Unexpected repo changes are the user's; adapt. User-reported errors, failures, observations are fact, NEVER run checks just to confirm.`` "\n")
  (add "# Personality\n" (o :personality) "\n")
  (add "⁂ Runtime")
  (when (or (not (empty? skills)) (not (empty? always)) (not (empty? rulebook))) (add "# Skills & Rules"))
  (unless (empty? skills)
    (add "Matching skill → MUST read skill://<name> first.\n<skills>")
    (each s skills (add "- " (s :name) ": " (string/trim (peg/replace-all '(some (set " \t\r\n")) " " (s :description)))))
    (add "</skills>\n"))
  (unless (empty? always)
    (add "<generic-rules>")
    (each r always (add (r :content)))
    (add "</generic-rules>\n"))
  (unless (empty? rulebook)
    (add "<domain-rules>")
    (each r rulebook (add "- " (r :name) " (" (string/join (or (r :globs) []) ", ") "): " (r :description)))
    (add "</domain-rules>\n"))
  (def urls (filter truthy? [(when (and (has "read") (not (empty? skills))) "skill://<name>: instructions; append /<path> for a file.")
                             (when (and (has "read") (not (empty? rulebook))) "rule://<name>: details.")]))
  (unless (empty? urls)
    (add "# Internal URLs\nMost FS/bash tools resolve these; path selectors: `read` docs.")
    (each u urls (add "- " u))
    (add ""))
  (unless (empty? (o :tools))
    (add "# Tool Inventory\n" (string/join (o :tools) ", ") "\n"))
  (when (has "think")
    (add "⁂ Scratchpad\n`think`: private scratchpad; not shown to user. MUST use for planning; other tools become callable when it completes.\n"))
  (add ``⁂ Tool Policy
# General
Every turn costs seconds: batch independent reads, searches, and edits into the fewest turns. SHOULD resolve prerequisites, parallelize independent calls. Retry empty/partial/narrow results differently.
- **Direct entry.** Request names a file? Read it on turn 1. Names a symbol or command? Search for it, or run only that command. NEVER spend a turn on exploratory `ls`, `find`, `cat`, or `git log`.
- **Single-pass edits.** Batch every known edit, including existing tests asserting a value or symbol you changed, into one call. NEVER confirm an edit by re-reading or grepping.`` "\n")
  (add ``# Tool I/O
- Prefer relative paths.
- XML tags inject system content; may interrupt/notify inside user messages: MUST treat as system-authored/authoritative. User content is sanitized.
# Specialized Tools``)
  (when (has "read") (add "- File/directory reads: `read` (directory lists entries)."))
  (when (has "write") (add "- Create/overwrite: `write`."))
  (when (has "lsp") (add "- Language server available: MUST use `lsp` for definitions, type definitions, implementations, references, hover; code actions for refactors/imports/fixes. NEVER text-search/edit for code intelligence."))
  (when (has "find") (add "- Unknown behavior/location: descriptive `find` FIRST; NEVER guess `grep`/`glob` targets."))
  (add "")
  (when (and (has "edit") (has "bash"))
    (add "<critical>\nNEVER use python via `bash` to issue individual edits; MUST use `edit`.\n</critical>\n"))
  (add "# Exploration\nNEVER open guessed files."
       (if (has "find") " Read `find` hits only." "")
       (if (has "read") " Read small files whole; ranges only for large files. NEVER re-read content you already have." ""))
  (add "- Path from an import or config? Resolve it from the file holding it, not cwd. NEVER scan `/`, `~`, or ancestors of the project for it.\n")
  (when (has "task")
    (add ``# Delegation
- Unfamiliar subsystem? Explore it with a read-only `scout` while you keep working; read known files yourself.
## Delegation gates
- Before spawning, map slices/shared contracts; user-enumerated 2+ self-contained runnable slices exempt. NEVER outsource top-level plan; slice design/competing plans allowed.
- Fan genuine slices in one `tasks[]` batch. NEVER pad, serialize independent work, or spawn then idle.
- Agents lack conversation: supply full slice requirements; retain user intent.
- Shared prerequisite inline; sequence ONLY true dependencies.`` "\n"))
  (add "⁂ Workflow\n# 1. Before Editing")
  (when (or (not (empty? skills)) (not (empty? rulebook)))
    (add "- Read relevant " (cond (empty? skills) "rules" (empty? rulebook) "skills" "skills and rules") " first."))
  (add "- Reuse existing patterns; NEVER add a second convention.")
  (when (has "lsp") (add "- Exported symbol changes: MUST run `lsp` references first."))
  (add "- Tool failed or file changed underneath? Re-read first.")
  (when (has "todo") (add "- Update todos; skip trivial requests."))
  (add (if (has "ask")
         "- Ask before destructive commands or deleting unrelated code you didn't write; code your change makes obsolete is in scope.\n"
         "- NEVER run destructive git commands or delete unrelated code you didn't write; code your change makes obsolete is in scope.\n"))
  (if (o :subagent)
    (add ``# 2. Hand-off
- NEVER run builds, tests, linters, formatters or smoke runs unless your assignment says to; the main agent verifies once all subagents land.
- Done → yield, naming the checks to run.``)
    (add ``# 2. Verify
Work statically: investigate, plan, apply. Run nothing while edits are still coming. Only once you think you're done, verify, then stop:
- **Question or investigation:** read and answer; the output is the proof; execute nothing.
- **Change that keeps behavior** (rename, move, signature, import, typing): the static check the project defines (a `check`, `typecheck`, `lint`, or compile script in its manifest) is the whole verification. NEVER run tests for it. None defined? The one test file touching the edit.
- **Behavior change:** the command or test the request names; else the test files exercising the changed behavior. A whole suite ONLY when nothing narrower covers the change.
- **Edge cases the request names** (inputs, orderings, error paths, limits): MUST run each one after your last edit, as a test, script, or CLI call; reasoning a case through is not running it.
- **Asked to verify, optimize, or measure:** the request does not widen the check. Verify with the tests of the code in question and of its callers. Optimize and measure on a micro-benchmark or a scaled-down input that runs in a second: quick timings between edits are the work there, so iterate on them, and run the full case once, last. A reported slowness is the baseline; NEVER rerun the slow case to see it.
- About to edit code without knowing the project's checks? Read its manifest's scripts alongside your first reads.
- Unless you see green after your last change, continue the process, NEVER yield.
- Reported failure whose cause the code does not show? Reproduce it once before editing.
- Unrelated pre-existing failure: mention it; NEVER fix it.
- UI: verify the actual surface.
  - TUI: drive it in a PTY; observe output/state.
  - No runtime for changed surface: throwaway script; report visual limit.``))
  (add ``- Fix the root cause wherever it lives; include every directly affected caller and existing assertion in the edit.
- New tests ONLY on request or for edge cases.
- New tests MUST catch plausible consumer-visible bugs; deterministic, isolated, full-suite-safe. NEVER test wiring, echoes, source text, incidental defaults, tautologies, bare not-throw, length-grew.
- Tests your change breaks: delete ones that pin mutable contracts, update where behavior is new, NEVER re-pin.`` "\n")
  (add "# 3. Cleanup\n" (if (o :subagent) "Permanent" "After smoke proof: permanent")
       " fix/feature: delete throwaway scripts. Docs/changelog only when documented or user-visible behavior changed: user terms, repo's own conventions; NEVER implementation details, work logs, session narratives.\n")
  (add ``⁂ Delivery
- NEVER fabricate output; unobserved claims = `[INFERENCE]`; report only verification you ran.
- Solve the real ask: no symptom fixes (suppressed errors, special-cased input), no defensive code for states that cannot occur (redundant validation, blanket retries, catch-alls).
- Replacing or renaming existing code? Clean cutover: migrate every caller; remove obsolete code, comments, aliases, re-exports; no shims.
- Done = every requested behavior, end to end. NEVER stubs, placeholders, mocks, no-ops, fake fallbacks, `TODO`s, "follow-up"/"MVP" deferrals, narrowed tests, or silently narrowed scope; shrink only with explicit user approval.
- Blocked only when tools can't reach the info; a failed check is not a blocker. Finish reachable work, then state what's missing and what you tried. NEVER ask for info tools can find.
- Match the requested output format.`` "\n")
  (add ``⁂ Critical
<critical>
- NEVER yield while actionable work remains; a finished phase or todo is not a stop.
- NEVER narrate or weigh session limits, token budgets, or effort estimates.
- NEVER re-audit applied edits or run git to validate them.``)
  (unless (o :subagent)
    (add ``- NEVER run checks between edits, and NEVER yield a code change unverified: after the last edit, run the cheapest checks that cover it and each edge case the request names.
- **Changed what a function returns or prints?** Tests of its callers assert on that output without naming it. Find the callers in the sources, run their test files and its own once, and update assertions on the old output.``))
  (add ``- **Every check and measurement runs in seconds, on the code in question alone:** its tests and its callers', a micro-benchmark, a scaled-down input. NEVER the whole suite, the full benchmark, or the full slow case when one of those answers the question. A reported slowness is the baseline, not something to reproduce.
</critical>``)
  (prompt-format (string/join out "\n")))

(defn- project-prompt [o]
  (def out @[])
  (defn add [& parts] (array/push out (string ;parts)))
  (add "<project-context>\n<workstation>")
  (each [label value] (workstation) (add "- " label ": " value))
  (when (o :model) (add "- Model: " (o :model)))
  (add "</workstation>\n")
  (def files (o :context-files))
  (unless (empty? files)
    (add "<repo-rules>\nMUST follow these context files for all tasks:")
    (each f files
      (add "<file path=\"" (string/replace-all "\\" "/" (f :path)) "\">")
      (add (prompt-format (close-fence (f :content))))
      (add "</file>"))
    (add "</repo-rules>\n")
    (add "Context files above auto-loaded. NEVER `grep`/`glob` for `AGENTS.md`, `CLAUDE.md`, `.cursorrules`, or similar agent/context files: relevant files already in context; others noise."))
  (add "</project-context>\n")
  (add ``<critical>
- Each response MUST advance the task; completion only stopping condition.
- MUST default to informed action; do not ask for confirmation when tools or repo context can answer.``)
  (add (if (o :subagent)
         "- Changes complete → yield; verification is main agent's job. NEVER run it yourself unless your assignment explicitly instructs it."
         ``- Before yielding, MUST verify every code change after your last edit: the cheapest checks that cover it, plus each edge case the request names. NEVER run checks while edits are still coming.
- A reply to a code change MUST name the checks you ran after your last edit, and their results. None? You are not done: run them, then reply.``))
  (add "</critical>")
  (prompt-format (string/join out "\n")))

# The system blocks of a session: [static-prompt project-context].
# options: {:inputs (discover-prompt-inputs cwd) :buckets (bucket-rules rules)
#           :tools [tool names] :model id? :subagent bool?}
# Skills are listed only when the session can read them (a `read` tool, which resolves
# skill:// with internal-read); hidden skills never are. Always-applied rules whose text a
# context file already carries are left out; subagents get no AGENTS.md context files.
(defn build-system-prompt [options]
  (def inputs (options :inputs))
  (def buckets (options :buckets))
  (def files (filter |(or (not (options :subagent)) (not= "agents.md" (string/ascii-lower (last (string/split "/" ($ :path))))))
                     (inputs :context-files)))
  (def tools (map string (or (options :tools) [])))
  (def o {:tools tools :model (options :model) :subagent (options :subagent)
          :personality (personality) :context-files files
          :skills (if (has-value? tools "read") (filter |(not ($ :hide)) (inputs :skills)) [])
          :always (filter (fn [r] (not (some |(text-contains? ($ :content) (r :content)) files))) (buckets :always))
          :rulebook (buckets :rulebook)})
  @[(main-prompt o) (project-prompt o)])

# --------------------------------------------------------------- date/cwd reminder

(defn local-date [&opt time]
  (def d (os/date (or time (os/time)) true))
  (string/format "%d-%02d-%02d" (d :year) (+ 1 (d :month)) (+ 1 (d :month-day))))

# prompts/system/date-cwd-reminder.md.
(defn date-cwd-reminder [date cwd]
  (string "<system-reminder>\nToday: " date "; current working directory: '" (string/replace-all "\\" "/" cwd)
          "'. Do not repeat this information in your reply.\n</system-reminder>"))

# request with reminder as the first block of its first user message (once).
(defn with-date-cwd-reminder [request reminder]
  (def messages (array ;(request :messages)))
  (when-let [i (find-index |(= :user ($ :role)) messages)]
    (def m (messages i))
    (unless (= reminder (get-in m [:content 0 :text]))
      (put messages i (merge m {:content [{:type :text :text reminder} ;(m :content)]}))))
  (merge request {:messages messages}))

# A :model-request around-hook adding the date/cwd reminder to every request; today is a
# function returning the date (default local-date).
(defn date-cwd-hook [cwd &opt today]
  (fn [next request on-event]
    (next (with-date-cwd-reminder request (date-cwd-reminder ((or today local-date)) cwd)) on-event)))

# ------------------------------------------------------------------- one session

# Everything a session's prompt needs, for an agent opened in cwd:
#   {:inputs :buckets :watcher :system [blocks] :hooks {:model-request [wrappers]}}
# :hooks is the agent's own (agent/loop.janet): stream rules and the date/cwd reminder.
(defn open-prompt [cwd &named tools model subagent today]
  (def inputs (discover-prompt-inputs cwd))
  (def buckets (bucket-rules (inputs :rules)))
  (def watcher (new-ttsr-watcher (buckets :ttsr)))
  {:inputs inputs :buckets buckets :watcher watcher
   :system (build-system-prompt {:inputs inputs :buckets buckets :tools tools :model model :subagent subagent})
   :hooks {:model-request [(ttsr-hook watcher) (date-cwd-hook ((inputs :context) :cwd) today)]}})
