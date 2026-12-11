# `better` (pa-core session_engine/better): rewrite a prompt into the deeper
# version a top professional would ask for, grounded in what a read-only
# helper reads from the repository, or check a delegation brief against it.
#
# - The helper runs on the session's own model with its system prompt (so its
#   requests reuse the session's cached prefix). Deepen mode starts from a
#   copy of the conversation (the prompt may lean on it); brief mode from no
#   messages. Nothing it does enters the session's history; its model calls
#   bill the session.
# - Its `eval` cells may only call `fs-read`, `fs-grep`, `fs-find` and
#   `fs-symbol` with literal arguments, one call per form; anything else is
#   refused with what it accepts. Each call takes one read from a budget that
#   starts where the project's learning puts it (rewrites that get discarded
#   start deeper) and grows by `growth-step` per grounding pass while the
#   helper still lists references it has not located, up to `read-ceiling`,
#   inside the run's `wall-clock`.
# - Its reply is the `<depth>`, `<unresolved>` and `<rewrite>` blocks (a lone
#   `<unchanged/>` in brief mode). Every path, command and symbol the
#   rewrite cites in backticks is checked against the repository; unverified
#   ones go back for one refine pass, and what still does not resolve is
#   named under the rewrite.
# - A rewrite ends with an `<acceptance>` block of checks (`run:`, `exists:`,
#   `grep:`). A prompt that carries one arms them, and every turn that ends
#   cleanly afterwards runs them in the background until they pass or
#   `max-rounds` rounds have run: a failure is the session's next input (the
#   session's :on-checks-failed queues it as a steer), a pass a compact
#   record. A prompt without a block disarms them.
# - The user's verdict on a `/better` rewrite (`sent_as_is`, `edited`,
#   `discarded`) folds into the project's learning, kept under the agent
#   dir's `better-learning/`.
# - A delegation brief is refined as deeply as its subagent may still
#   delegate (Rieseberg's Depth, in delegation levels): a leaf's first pass
#   gets half the learned reads and asks for a brief complete enough to
#   finish in one session; each level the subagent may hand on adds half
#   the learned reads and asks the brief to name its independent parts.
# - Each run, its mode, how it ended, its refine pass, the user's verdict
#   and each check round with its checks are the session's `better` facts
#   (`agent better prompt`); a brief scaled to the delegation bound is
#   `agent rlm delegation depth`'s.

(use ../dsl)
(import ../tools :as tools)
(import ../symbol_index :as symbols)
(import ../spill :as spill)
(import ../types :as types)
(import ../std/json :as json)
(import ../std/sha256 :as sha256)
(import ../ai/providers :as providers)
(import ../ai/models :as models)
(import ./cost :as cost)
(import ./family :as family)

(def read-ceiling "The most reads one run makes, every pass together." 24)
(def growth-step "Reads each grounding pass (and the refine pass) adds." 4)
(def grace-turns "Model turns past the read budget: the one that meets it, and one to answer." 2)
(def wall-clock "The longest one run takes, in seconds." 180)
(def- pass-reserve 30)
(def- result-max-chars 12000)
(def max-rounds "Check rounds one armed set runs before it stops re-running on its own." 3)
(def checks-custom-type "The custom type of an acceptance-check round's row." "better_checks")
(def- checks-tag "[acceptance checks]")
(def- check-timeout-ms (* 5 60 1000))
(def- failure-tail-chars 1500)

(def missing-rewrite "Why a reply did not parse." "the helper's reply has no <rewrite> block")

# ------------------------------------------------------------------
# The reply contract

(defn- last-block
  "The text between the last `<tag>` and the `</tag>` after it."
  [text tag]
  (def open (string "<" tag ">"))
  (when-let [at (last (string/find-all open text))
             start (+ at (length open))
             end (string/find (string "</" tag ">") text start)]
    (string/slice text start end)))

(defn parse-reply
  ```One helper reply: {:rewrite text-or-nil :unresolved [...]}, the rewrite nil
  when the helper answered `<unchanged/>`; raises `missing-rewrite` otherwise.
  The last block of each kind wins.```
  [text]
  (def unresolved
    (if-let [block (last-block text "unresolved")]
      (seq [line :in (string/split "\n" block)
            :let [l (string/trim (string/triml (string/trim line) "-*•"))]
            :unless (or (empty? l) (= "none" (string/ascii-lower l)))]
        l)
      @[]))
  (def rewrite (when-let [b (last-block text "rewrite")] (string/trim b)))
  (cond
    (and rewrite (not (empty? rewrite))) {:rewrite rewrite :unresolved unresolved}
    (string/find "<unchanged/>" text) {:rewrite nil :unresolved unresolved}
    (error missing-rewrite)))

# ------------------------------------------------------------------
# The instructions

(def- read-only-rules
  "This helper is read-only, and the host enforces it. `eval` accepts only file reads with literal arguments, one call per form: `(fs-read \"src/lib.janet\" :start 1 :limit 80)` reads a file, `(fs-grep \"defn parse\" :dir \"src\" :glob \"**/*.janet\")` searches, `(fs-find \"**/*.json\")` lists files, `(fs-symbol \"parse\")` finds where a name is defined and used. Definitions, `bash`, `fs-edit`, `fs-write` and every other function are refused. Do not carry out the task.")

(def- acceptance-rules
  "End the rewrite with an <acceptance> block: one check per line that passes only once the task is done, each `run: <command>` (a test, build, or lint command that exits 0), `exists: <path>`, or `grep: <path> <literal text>`. Prefer the narrowest test that proves the change. Use only programs you located; a path may name a file the task creates. The host runs these checks when the work's turn ends and reports any that fail.")

(def- reply-format
  "Reply with exactly these blocks:\n<depth>\nyour short answers to (1)-(4)\n</depth>\n<unresolved>\none reference per line that the prompt depends on and you have not located yet (leave it empty when none)\n</unresolved>\n<rewrite>\nthe rewritten prompt, ready to send as is\n</rewrite>")

(def- reminder "In brief mode, `<unchanged/>` alone still means the brief needs no fix.")

(defn first-pass
  ```The first-pass message of a run in `mode` ("deepen" or "brief"); a
  brief's `levels` are how many levels its subagent may still delegate
  (nil when the session runs no children).```
  [mode task cwd reads &opt levels]
  (if (= mode "brief")
    (string "<prime_better mode=\"brief\">\nThe brief below will be handed to a subagent that works in `" cwd "`. Check it against the repository before it goes out: every path, name, and command it mentions must exist there (or run read-only). Fix what is wrong or missing: a wrong path, a renamed symbol, a command that does not resolve, no way to tell the work is done (a brief with no <acceptance> block has none). Keep everything else as written."
            (cond
              (nil? levels) ""
              (zero? levels) "\n\nThe subagent cannot delegate further: the brief must be complete enough to finish in one session, every step and check spelled out."
              (string "\n\nThe subagent may delegate " levels " more level(s) below itself: where the task has independent parts each large enough to hand on, name them, each with its own acceptance check."))
            "\n\n"
            read-only-rules " You have " reads " reads for this pass.\n\nWhen nothing needs fixing, reply with `<unchanged/>` alone. Otherwise answer (1)-(4) briefly in <depth> (what a top professional would add, the rawest material, the methods and tools, what would show the result is right) and return the fixed brief.\n\n"
            acceptance-rules "\n\n" reply-format "\n\n<prompt>\n" task "\n</prompt>\n</prime_better>")
    (string "<prime_better mode=\"deepen\">\nRewrite the prompt below into the version a top professional in its field would ask for: deeper, not bigger. The working directory is `" cwd "`.\n\n"
            read-only-rules " You have " reads " reads for this pass.\n\n1. Find and read what the prompt touches first: the code, files, docs, tests, and logs. Ground every statement in something you read.\n2. Answer briefly: (1) what a top professional would do here that the prompt does not ask for; (2) the rawest material they would start from, rather than something already summarized; (3) the specific methods and tools they would use; (4) what, other than the model or the user, would show the result is right (a test, a command, a measurement, a file to compare against).\n3. Rewrite the prompt to ask for exactly that. Keep the user's goal and voice. Name the concrete files, symbols, and commands you found, each in `backticks`, and say what will prove the result right. Cite only what you located; never invent a path, name, or command.\n\n"
            acceptance-rules "\n\n" reply-format "\n\n<prompt>\n" task "\n</prompt>\n</prime_better>")))

(defn grounding-pass
  "The message of a grounding pass: the helper listed `unresolved` references and gets `reads` more."
  [unresolved reads]
  (string "You listed references you have not located yet:\n" (string/join unresolved "\n")
          "\n\nYou have " reads " more reads. Locate them (or confirm they do not exist), then reply again with all three blocks. " reminder))

(defn refine-pass
  "The message of the refine pass: references the rewrite cites that do not resolve."
  [unverified reads]
  (string "These references in your reply do not resolve in the repository (no such path, no file defines the name, or the program is not installed):\n"
          (string/join (map |(string "- `" $ "`") unverified) "\n")
          "\n\nYou have " reads " more reads. Replace each with what the repository really has, or drop it; never keep a reference you have not located. Reply again with all three blocks. " reminder))

# ------------------------------------------------------------------
# The read-only helper's cells

(def edit-refused
  "The answer to anything but a file read."
  "Refused: the /better helper is read-only. It cannot edit, write, or delete files, or evaluate code. Read what you need with eval's file readers, then reply with your <rewrite> block.")

(def- eval-accepts
  "eval in this read-only helper accepts only file reads with literal arguments, one call per form, e.g. `(fs-read \"src/lib.janet\" :start 1 :limit 80)`, `(fs-grep \"defn parse\" :dir \"src\")`, `(fs-find \"**/*.json\")`, `(fs-symbol \"parse\")`.")

(def- readers {'fs-read tools/fs-read 'fs-grep tools/fs-grep 'fs-find tools/fs-find 'fs-symbol symbols/fs-symbol})

(defn- literal? [x] (or (string? x) (number? x) (keyword? x) (boolean? x) (nil? x)))

(defn read-calls
  "The literal read calls of cell `code`: [[name args] ...]; raises the reason for anything else."
  [code]
  (def [ok forms] (protect (parse-all code)))
  (unless ok (errorf "the cell does not parse (%s)" forms))
  (when (empty? forms) (error "the cell is empty"))
  (seq [f :in forms]
    (unless (and (tuple? f) (= :parens (tuple/type f)) (readers (first f)) (all literal? (slice f 1)))
      (errorf "`%s` is not a file read with literal arguments" (string/format "%q" f)))
    [(first f) (slice f 1)]))

(defn- render [v]
  (cond
    (bytes? v) (string v)
    (and (indexed? v) (all dictionary? v) (all |($ :path) v))
    (string/join (map |(if ($ :line) (string ($ :path) ":" ($ :line) ": " ($ :text)) (string/format "%q" $)) v) "\n")
    (indexed? v) (string/join (map |(if (bytes? $) $ (string/format "%q" $)) v) "\n")
    (dictionary? v) (if-let [t (v :text)] (string t) (string/format "%q" v))
    (string/format "%q" v)))

(defn read-cell
  ```Run one helper cell's reads in `scope` against `budget` (@{:used :limit});
  `progress` hears each call's label. Returns the result text.```
  [code scope budget &opt progress]
  (def [ok calls] (protect (read-calls code)))
  (if (not ok)
    (string "Refused: " calls ". " eval-accepts)
    (let [ctx @{:scope scope :kernel @{}}
          sections @[]]
      (each [name args] calls
        (when (>= (budget :used) (budget :limit))
          (array/push sections (string "The read budget for this pass is used up (" (budget :limit) " reads). Reply now with your <depth>, <unresolved>, and <rewrite> blocks; list under <unresolved> what you could not locate yet."))
          (break))
        (update budget :used inc)
        (when progress (progress (string/format "%s %s" name (string/join (map |(string/format "%j" $) args) " "))))
        (def [ok v] (protect ((bind-tool (readers name) ctx) ;args)))
        (array/push sections (if ok (render v) (string name " failed: " v))))
      (def text (string/join sections "\n\n"))
      (if (> (length text) result-max-chars)
        (string (string/slice text 0 result-max-chars) "\n[output cut at " result-max-chars " characters; read a narrower range]")
        text))))

# ------------------------------------------------------------------
# Verification of the references a rewrite cites

(defn cited-references
  "The references `text` cites in backticks: [{:kind :path|:command|:symbol :text}], each once."
  [text]
  (def out @[])
  (eachp [i span] (string/split "`" text)
    (def span (string/trim span))
    (when (and (odd? i) (not (empty? span)) (not (some |(string/find $ span) ["*" "?" "{" "<" "\"" "'" "="])))
      (def words (filter |(not (empty? $)) (string/split " " span)))
      (def path (first (string/split ":" span)))
      (def base (last (string/split "/" path)))
      (def dot (last (string/find-all "." base)))
      (def ext (when (and dot (pos? dot)) (string/slice base (inc dot))))
      (def ref
        (cond
          (> (length words) 1) {:kind :command :text span}
          (and (or (string/find "/" path) (and ext (not (empty? ext)) (peg/match ~(* (some (+ (range "az" "AZ" "09"))) -1) ext)))
               (not (string/has-suffix? "()" path)) (not (string/find "::" span)))
          {:kind :path :text path}
          (let [symbol (string/trimr span "()")
                last-part (last (string/split ":" (last (string/split "." symbol))))]
            (when (and (> (length last-part) 1)
                       (peg/match ~(* (some (+ (range "az" "AZ" "09") "_")) -1) last-part)
                       (not (peg/match ~(* (some (range "09")) -1) last-part))
                       (or (some |(string/find $ symbol) ["." ":" "_"]) (peg/find ~(range "AZ") last-part)))
              {:kind :symbol :text symbol}))))
      (when (and ref (not (find |(deep= $ ref) out))) (array/push out ref))))
  out)

(defn- program-on-path? [scope program]
  (and (not (string/find "/" program))
       (truthy? (some |(= :file (os/stat (string $ "/" program) :mode))
                      (string/split ":" (types/scope-getenv scope "PATH" ""))))))

(defn resolves?
  "Whether reference `ref` resolves in `scope`'s repository."
  [ref scope]
  (def root (scope :cwd))
  (def ctx @{:scope scope :kernel @{}})
  (case (ref :kind)
    :path (let [p (if (string/has-prefix? "./" (ref :text)) (string/slice (ref :text) 2) (ref :text))]
            (or (truthy? (os/stat (string root "/" p)))
                (and (not (string/find "/" p))
                     (not (empty? ((bind-tool tools/fs-find ctx) (string "**/" p) :limit 1))))))
    :command (let [program (first (string/split " " (ref :text)))]
               (or (program-on-path? scope program) (= :file (os/stat (string root "/" program) :mode))))
    :symbol (let [word (last (string/split ":" (last (string/split "." (ref :text)))))
                  peg (string/format "(* (! (> -1 (+ (range \"az\" \"AZ\" \"09\") \"_\"))) %j (! (+ (range \"az\" \"AZ\" \"09\") \"_\")))" word)]
              (not (empty? ((bind-tool tools/fs-grep ctx) nil :peg peg :limit 1))))))

# ------------------------------------------------------------------
# Acceptance checks

(defn parse-acceptance
  ```The checks of `text`'s last <acceptance> block, or nil without one: each
  {:kind "run" :command} | {:kind "exists" :path} | {:kind "grep" :path
  :pattern} | {:kind "unrecognized" :line}.```
  [text]
  (when-let [block (last-block text "acceptance")]
    (def checks
      (seq [line :in (string/split "\n" block)
            :let [l (string/trim (string/triml (string/trim line) "-*"))]
            :unless (empty? l)]
        (def colon (string/find ":" l))
        (def kind (when colon (string/trim (string/slice l 0 colon))))
        (def arg (when colon (string/trim (string/slice l (inc colon)))))
        (def space (when arg (string/find " " arg)))
        (cond
          (or (nil? arg) (empty? arg)) {:kind "unrecognized" :line l}
          (= kind "run") {:kind "run" :command arg}
          (= kind "exists") {:kind "exists" :path arg}
          (and (= kind "grep") space (not (empty? (string/trim (string/slice arg space)))))
          {:kind "grep" :path (string/slice arg 0 space) :pattern (string/trim (string/slice arg space))}
          {:kind "unrecognized" :line l})))
    (unless (empty? checks) checks)))

(defn check-label [c]
  (case (c :kind)
    "run" (string "run: " (c :command))
    "exists" (string "exists: " (c :path))
    "grep" (string "grep: " (c :path) " " (c :pattern))
    (c :line)))

(defn- literal-occurs? [needle path]
  (case (os/stat path :mode)
    :file (truthy? (string/find needle (slurp path)))
    :directory (truthy? (some |(literal-occurs? needle (string path "/" $))
                              (filter |(not (index-of $ [".git" "node_modules" "target"])) (os/dir path))))
    false))

(defn run-checks
  ```Run `checks` in directory `cwd` with gate runner `runner` ({:run-gate (fn
  [command timeout-ms])}): [{:kind :check :passed :reason}] in order.```
  [checks cwd runner]
  (seq [c :in checks]
    (def reason
      (case (c :kind)
        "run" (let [[ok r] (protect ((runner :run-gate) (c :command) check-timeout-ms))]
                (cond
                  (not ok) (string "failed to run: " r)
                  (and (= 0 (r :status)) (not (r :timed-out))) nil
                  (let [out (string/trim (string/join (filter |(not (empty? $)) [(get r :stdout "") (get r :stderr "")]) "\n"))
                        tail (if (> (length out) failure-tail-chars) (string/slice out (- (length out) failure-tail-chars)) out)]
                    (string (if (r :timed-out) "timed out" (string "exited with code " (r :status)))
                            "; output tail:\n" (if (empty? tail) "(no output)" tail)))))
        "exists" (unless (os/stat (string cwd "/" (c :path))) (string (c :path) " does not exist"))
        "grep" (let [[ok found] (protect (literal-occurs? (c :pattern) (string cwd "/" (c :path))))]
                 (cond (not ok) (string (c :path) ": " found)
                       found nil
                       (string/format "%j does not occur in %s" (c :pattern) (c :path))))
        (string/format "%j is not an acceptance check (write `run: <command>`, `exists: <path>`, or `grep: <path> <text>`)" (c :line))))
    {:kind (c :kind) :check (check-label c) :passed (nil? reason) :reason reason}))

(defn note-fact
  ```Count `better` fact `fact` (a suffix of the `agent better prompt`
  counts: "run", "completed", "sent_as_is", ...) on session `s`.```
  [s fact]
  (when-let [f (s :on-fact)] (f "better.fact" {:fact fact})))

(defn arm
  ```Arm (or disarm) session `s`'s checks for a prompt: one with an
  <acceptance> block replaces them, one without disarms them; a round's own
  notice leaves them as they are.```
  [s text]
  (unless (string/has-prefix? checks-tag text)
    (put s :better-checks (when-let [checks (parse-acceptance text)]
                            @{:checks checks :rounds 0 :status "pending"}))))

(defn after-turn
  ```After a turn of `s` that ended cleanly: start a round of its armed checks
  in the background (none while one runs, after a pass, or past
  `max-rounds`). The round's result is given to the channel at (s
  :better-round).```
  [s]
  (def armed (s :better-checks))
  (when (and armed (not (armed :running)) (not= (armed :status) "passed") (< (armed :rounds) max-rounds))
    (put armed :running true)
    (note-fact s "check_round")
    (def done (ev/chan 1))
    (put s :better-round done)
    (ev/spawn
      (def [ok outcomes] (protect (run-checks (armed :checks) ((s :scope) :cwd) (s :gate-runner))))
      (def outcomes (if ok outcomes [{:kind "round" :check "the round" :passed false :reason (string outcomes)}]))
      (def failed (filter |(not ($ :passed)) outcomes))
      (each o outcomes (note-fact s (if (o :passed) "check_passed" "check_failed")))
      (def report (string/join (map |(string (if ($ :passed) "PASS " "FAIL ") ($ :check) (if ($ :reason) (string "\n  " ($ :reason)) "")) outcomes) "\n"))
      (def handle (string spill/handle-prefix (spill/spill (s :spill-dir) report)))
      (merge-into armed {:running false :rounds (inc (armed :rounds)) :outcomes outcomes :evidence handle
                         :status (if (empty? failed) "passed" "failed")})
      (def notice
        (if (empty? failed)
          (string checks-tag " passed (" (length outcomes) "/" (length outcomes) "); report " handle)
          (string checks-tag " " (length failed) " of " (length outcomes) " failed (round " (armed :rounds) " of " max-rounds "); report " handle "\n\n"
                  (string/join (map |(string "- " ($ :check) ": " ($ :reason)) failed) "\n"))))
      # A failure is the session's next input; a pass is only recorded.
      (if (and (not (empty? failed)) (s :on-checks-failed))
        ((s :on-checks-failed) notice)
        (array/push (s :owed-rows) {:role :user :custom checks-custom-type :text notice}))
      ((s :on-event) {:type :better-checks :status (armed :status) :evidence handle})
      (ev/give done (armed :status)))))

(defn checks-status
  "The kernel's `better :status true`: where the armed checks stand."
  [s]
  (def armed (s :better-checks))
  (if armed
    {:status (if (armed :running) "pending" (armed :status)) :rounds (armed :rounds)
     :checks (map check-label (armed :checks)) :outcomes (armed :outcomes) :evidence (armed :evidence)}
    {:status "none"}))

# ------------------------------------------------------------------
# The project's learning

(def- accepted 1000)
(def- recency-weight-pct 30)
(def- min-samples 3)
(def cold-budget "The first pass's reads before a project has enough verdicts." 8)
(def- lean-budget 4)
(def- depth-span 8)
(def cold-estimate {:samples 0 :acceptance accepted})
(def outcomes "What the user did with a rewrite, and its score." {"sent_as_is" accepted "edited" (/ accepted 2) "discarded" 0})

(defn learning-path
  "Where the agent dir `agent-dir` keeps project `project`'s learning."
  [agent-dir project]
  (string agent-dir "/better-learning/" (string/slice (sha256/digest project) 0 16) ".json"))

(defn observe
  "The estimate after the user's `outcome` (a key of `outcomes`)."
  [est outcome]
  (def score (outcomes outcome))
  {:samples (inc (est :samples))
   :acceptance (if (zero? (est :samples))
                 score
                 (max 0 (min accepted (+ (est :acceptance) (math/trunc (/ (* (- score (est :acceptance)) recency-weight-pct) 100))))))})

(defn first-pass-budget
  "The reads a project's first pass starts with."
  [est]
  (if (< (est :samples) min-samples)
    cold-budget
    (+ lean-budget (div (+ (* (- accepted (min accepted (est :acceptance))) depth-span) (div accepted 2)) accepted))))

(defn estimate
  "The project's stored estimate at `path`, or the cold one."
  [path]
  (def [ok v] (protect (json/decode (slurp path))))
  (def e (when (and ok (dictionary? v) (= 1 (v :schema))) (v :estimate)))
  (if (and (dictionary? e) (int? (e :samples)) (int? (e :acceptance)) (<= 0 (e :acceptance) accepted))
    {:samples (e :samples) :acceptance (e :acceptance)}
    cold-estimate))

(defn note-outcome
  "Fold `outcome` into the learning at `path` (written atomically)."
  [path outcome]
  (unless (outcomes outcome) (error "outcome must be sent_as_is, edited, or discarded"))
  (def next (observe (estimate path) outcome))
  (def dir (string/slice path 0 (last (string/find-all "/" path))))
  (var at "")
  (each part (filter |(not (empty? $)) (string/split "/" dir))
    (set at (string at "/" part))
    (unless (os/stat at) (os/mkdir at)))
  (def tmp (string path ".tmp"))
  (spit tmp (json/encode {:schema 1 :estimate next}))
  (os/rename tmp path)
  next)

# ------------------------------------------------------------------
# One run

(defn run
  ```Run `better` for session `s` on model `target`: request {:task :mode :cwd}. Returns
  {:rewrite text :unchanged bool :unverified [...]}; raises when the reply
  does not parse or the run is cancelled (`cancelled` answers true).
  `progress` hears each read's label.```
  [s target request &named progress cancelled]
  (def mode (get request :mode "deepen"))
  (unless (index-of mode ["deepen" "brief"]) (errorf "better: mode must be deepen or brief, not %s" mode))
  (note-fact s "run")
  (when (= mode "brief") (note-fact s "brief_run"))
  (def r
    (try
      (do
        (def task (request :task))
        (def cwd (if (request :cwd) (types/scope-path (s :scope) (request :cwd)) ((s :scope) :cwd)))
        (def scope (merge (s :scope) {:cwd cwd}))
        (def deadline (+ (os/clock :monotonic) wall-clock))
        (def learning (when (s :agent-dir) (learning-path (s :agent-dir) ((s :scope) :cwd))))
        # A delegation brief's subagent may delegate `levels` more levels below
        # itself (the family's bound less the child's depth).
        (def levels (when (and (= mode "brief") (s :family)) (max 0 (- family/max-depth (inc (get s :depth 0))))))
        (when levels (when-let [f (s :on-fact)] (f "rlm.depth_scaled_brief" {})))
        (def learned (first-pass-budget (if learning (estimate learning) cold-estimate)))
        (def budget @{:used 0 :limit (if levels (max growth-step (min read-ceiling (div (* learned (inc levels)) 2))) learned)})
        (def messages (if (= mode "deepen") (array ;(s :messages)) @[]))
        (defn ask []
          (when (and cancelled (cancelled)) (error "cancelled"))
          (def r (providers/stream-turn target {:system (s :system) :messages messages :script (s :script)
                                                :thinking (s :thinking-level)}))
          (def usage (get r :usage {}))
          (update (s :usage) :input + (get usage :input 0))
          (update (s :usage) :output + (get usage :output 0))
          (cost/record (s :meter) (models/cost (target :model) usage))
          (r :message))
        (defn pass [text]
          (array/push messages {:role :user :text text})
          (var past 0)
          (var reply nil)
          (while (nil? reply)
            (def m (ask))
            (array/push messages {:role :assistant :text (get m :text "") :calls (get m :calls [])})
            (when (>= (budget :used) (budget :limit)) (++ past))
            (if (or (empty? (get m :calls [])) (> past grace-turns) (> (os/clock :monotonic) deadline))
              (set reply (get m :text ""))
              (each c (m :calls)
                (array/push messages {:role :tool :id (c :id) :text (read-cell (c :code) scope budget progress)}))))
          (parse-reply reply))
        (defn grow [] (put budget :limit (min read-ceiling (+ (budget :limit) growth-step))))
        (var parsed (pass (first-pass mode task cwd (budget :limit) levels)))
        (while (and (not (empty? (parsed :unresolved))) (< (budget :limit) read-ceiling)
                    (> (- deadline (os/clock :monotonic)) pass-reserve))
          (def before (budget :limit))
          (grow)
          (set parsed (pass (grounding-pass (parsed :unresolved) (- (budget :limit) before)))))
        (defn unverified [] (if-let [r (parsed :rewrite)]
                              (seq [ref :in (cited-references r) :unless (resolves? ref scope)] (ref :text))
                              @[]))
        (var missing (unverified))
        (when (and (not (empty? missing)) (> (- deadline (os/clock :monotonic)) pass-reserve))
          (def before (budget :limit))
          (grow)
          (note-fact s "verification_pass")
          (set parsed (pass (refine-pass missing (- (budget :limit) before))))
          (set missing (unverified)))
        (def rewrite (or (parsed :rewrite) task))
        {:rewrite (if (empty? missing)
                    rewrite
                    (string rewrite "\n\n(Not found in the repository: " (string/join (map |(string "`" $ "`") missing) ", ") ")"))
         :unchanged (nil? (parsed :rewrite)) :unverified missing})
      ([err fib]
        (note-fact s (if (or (and cancelled (cancelled)) (= err "cancelled")) "cancelled" "failed"))
        (propagate err fib))))
  (note-fact s "completed")
  (when (and (= mode "brief") (r :unchanged)) (note-fact s "brief_unchanged"))
  r)

# ------------------------------------------------------------------
# The kernel function

(def-tool better
  ```Rewrite `task` into the deeper prompt a top professional would ask for,
  grounded in what a read-only helper reads from the repository (:cwd, default
  the session's directory), and return it; :mode "brief" checks a
  delegation brief instead and returns it unchanged when nothing needs
  fixing. The rewrite ends with an <acceptance> block of checks that run
  when a turn that sent it ends. With :status true nothing runs: where the
  armed checks stand, {:status "none"|"pending"|"passed"|"failed" ...}.```
  {:effect :state}
  [&opt task [:maybe :string] &named cwd [:maybe :string] mode [:maybe :string] status [:maybe :boolean]]
  (cond
    (and status (or task cwd mode)) (error "better: :status takes no task, :cwd or :mode")
    status ((ctx :host-call) "better.checks" {})
    (nil? task) (error "better: pass the task to improve, or :status true")
    (((ctx :host-call) "better.run" {:task task :mode (or mode "deepen") :cwd cwd}) :rewrite)))
