# Ported from pa-core session_engine/better (reply.rs, verify.rs, checks.rs,
# learning.rs, tests.rs), auxiliary_model.rs and the runtime's
# `session.record_better_outcome`.
(use ./harness)
(import ../src/agent :as agent)
(import ../src/types :as types)
(import ../src/ai/models :as models)
(import ../src/std/json :as json)
(import ../src/engine/better :as better)
(import ../src/engine/auxiliary-model :as auxiliary)
(import ../src/runtime/side_runs :as side-runs)
(import ../src/engine/turn :as turn)
(import ../src/kernel/facts :as facts)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-better-" (os/time) "-" (math/floor (* 1000 (os/clock)))))
(os/mkdir tmp)

(deftest the-last-blocks-win-and-unresolved-lines-are-cleaned
  (is= {:rewrite "Fix `parse_expr` in `src/parser.rs`." :unresolved @["`src/lexer.rs`" "parse_expr"]}
       (better/parse-reply (string "Format: <rewrite>...</rewrite>\n<depth>(1) more</depth>\n"
                                   "<unresolved>\n- `src/lexer.rs`\n* parse_expr\n\nnone\n</unresolved>\n"
                                   "<rewrite>\n  Fix `parse_expr` in `src/parser.rs`.\n</rewrite>"))))

(deftest unchanged-without-a-rewrite-parses-and-nothing-else-does
  (is= {:rewrite nil :unresolved @[]} (better/parse-reply "<unchanged/>"))
  (throws (better/parse-reply "I fixed the parser for you.") better/missing-rewrite)
  (throws (better/parse-reply "<rewrite>   </rewrite>") better/missing-rewrite))

(deftest backticked-spans-classify-into-paths-commands-and-symbols
  (is= @[{:kind :symbol :text "parse_expr"} {:kind :path :text "src/parser.rs"}
         {:kind :symbol :text "Parser::new"} {:kind :path :text "parser.rs"}
         {:kind :command :text "cargo test -p parser"}]
       (better/cited-references
         (string "Fix `parse_expr` in `src/parser.rs:42` (see `Parser::new` and `parser.rs`); run "
                 "`cargo test -p parser`, not `true`, `42`, `*.rs`, or `parse_expr` again."))))

(deftest the-last-block-parses-one-check-per-line-and-keeps-what-is-not-a-check
  (is= [@[{:kind "run" :command "cargo test -p parser"} {:kind "exists" :path "src/parser.rs"}
          {:kind "grep" :path "src/parser.rs" :pattern "fn parse_expr"}
          {:kind "unrecognized" :line "make it fast"} {:kind "unrecognized" :line "grep: src/lib.rs"}]
        nil nil]
       [(better/parse-acceptance (string "Quoting the format: <acceptance>run: no</acceptance>\nFix the parser.\n"
                                         "<acceptance>\n- run: cargo test -p parser\n* exists: src/parser.rs\n\n"
                                         "- grep: src/parser.rs fn parse_expr\n- make it fast\n- grep: src/lib.rs\n"
                                         "</acceptance>"))
        (better/parse-acceptance "Fix the parser.")
        (better/parse-acceptance "<acceptance>\n\n</acceptance>")]))

(deftest each-check-runs-and-a-failure-keeps-its-raw-reason
  (def dir (string tmp "/checks"))
  (os/mkdir dir)
  (os/mkdir (string dir "/src"))
  (spit (string dir "/src/parser.rs") "pub fn parse_expr() {}\n")
  # Answers each command with the exit code its text names, never spawning.
  (def runner {:run-gate (fn [command _]
                           (def code (scan-number (string/slice command 5)))
                           {:status code :stdout "" :stderr (if (zero? code) "" "1 test failed")})})
  (def checks (better/parse-acceptance
                (string "<acceptance>\nrun: exit 0\nrun: exit 1\nexists: src/parser.rs\nexists: src/lexer.rs\n"
                        "grep: src/parser.rs fn parse_expr\ngrep: src fn parse_expr\n"
                        "grep: src/parser.rs fn parse_stmt\nnot a check\n</acceptance>")))
  (is= @[nil "exited with code 1; output tail:\n1 test failed" nil "src/lexer.rs does not exist" nil nil
         "\"fn parse_stmt\" does not occur in src/parser.rs"
         "\"not a check\" is not an acceptance check (write `run: <command>`, `exists: <path>`, or `grep: <path> <text>`)"]
       (map |($ :reason) (better/run-checks checks dir runner))))

(deftest the-helper-runs-literal-reads-and-refuses-anything-else
  (def dir (string tmp "/reads"))
  (os/mkdir dir)
  (spit (string dir "/a.txt") "one\ntwo\nthree\n")
  (def scope (types/make-scope :cwd dir))
  (def budget @{:used 0 :limit 2})
  (is= ["two" (string "Refused: `(def x 1)` is not a file read with literal arguments. "
                      "eval in this read-only helper accepts only file reads with literal arguments, one call per form, e.g. "
                      "`(fs-read \"src/lib.janet\" :start 1 :limit 80)`, `(fs-grep \"defn parse\" :dir \"src\")`, "
                      "`(fs-find \"**/*.json\")`, `(fs-symbol \"parse\")`.")
        (string "a.txt\n\nThe read budget for this pass is used up (2 reads). Reply now with your <depth>, "
                "<unresolved>, and <rewrite> blocks; list under <unresolved> what you could not locate yet.")]
       [(better/read-cell "(fs-read \"a.txt\" :start 2 :limit 1)" scope budget)
        (better/read-cell "(def x 1)" scope budget)
        (better/read-cell "(fs-find \"*.txt\") (fs-read \"a.txt\")" scope budget)]))

(deftest the-first-pass-budget-follows-a-whole-sequence-of-outcomes
  (var est better/cold-estimate)
  (is= @[8 8 4 6 8 9 9 7 6 6]
       (seq [o :in ["sent_as_is" "sent_as_is" "sent_as_is" "discarded" "discarded" "discarded"
                    "edited" "sent_as_is" "sent_as_is" "sent_as_is"]]
         (set est (better/observe est o))
         (better/first-pass-budget est))))

(deftest a-recorded-outcome-persists-per-project-and-a-corrupt-file-starts-cold
  (def agent-dir (string tmp "/agent"))
  (def s @{:agent-dir agent-dir :scope (types/make-scope :cwd "/work/parser")})
  (def rt @{:sessions @{"s1" @{:session s}}})
  (def record (side-runs/methods "session.record_better_outcome"))
  (throws (record rt nil {:id "s1" :outcome "loved"}) "outcome must be sent_as_is, edited, or discarded")
  (is= nil (record rt nil {:id "s1" :outcome "discarded"}))
  (def path (better/learning-path agent-dir "/work/parser"))
  # The save is off the reply's path: wait for the file it writes.
  (while (not (os/stat path)) (ev/sleep 0))
  (is= {:samples 1 :acceptance 0} (better/estimate path))
  (spit path "{\"schema\":1,\"estimate\":{\"sam")
  (is= better/cold-estimate (better/estimate path)))

(deftest a-cell-gets-a-grounded-rewrite-and-the-history-keeps-none-of-the-helper
  (def dir (string tmp "/run"))
  (os/mkdir dir)
  (spit (string dir "/parser.janet") "(defn parse-expr [] nil)\n")
  (def rewrite "Fix `parser.janet`: make `parse-expr` total.\n<acceptance>\nexists: parser.janet\n</acceptance>")
  (def s (agent/open-session {:scope (types/make-scope :cwd dir)
                              :script @[{:code "(better \"fix the parser\")"}
                                        {:code "(fs-read \"parser.janet\")"}
                                        {:text (string "<depth>(4) the tests</depth>\n<unresolved>\n</unresolved>\n<rewrite>\n" rewrite "\n</rewrite>")}
                                        {:text "done"}]}))
  (defer (agent/close-session s)
    (is= {:text "done" :steps 2 :stop :answered} (agent/run-turn s "go"))
    (def results (filter |(= ($ :role) :tool) (s :messages)))
    (is= 1 (length results))
    (is (string/find "make `parse-expr` total" ((first results) :text)))))

(deftest an-armed-check-fails-steers-then-passes-and-is-recorded
  (def dir (string tmp "/armed"))
  (os/mkdir dir)
  (def steered @[])
  (def s (agent/open-session {:scope (types/make-scope :cwd dir) :spill-dir (string dir "/.spill")
                              :on-checks-failed |(array/push steered $)
                              :script @[{:text "working"} {:text "made it"} {:text "next"}]}))
  (defer (agent/close-session s)
    (agent/run-turn s "Create done.txt.\n<acceptance>\nexists: done.txt\n</acceptance>")
    (is= "failed" (ev/take (s :better-round)))
    (is= 1 (length steered))
    (is (string/has-prefix? "[acceptance checks] 1 of 1 failed (round 1 of 3)" (first steered)))
    (spit (string dir "/done.txt") "")
    # The steered notice is the next turn's input and keeps the checks armed.
    (agent/run-turn s (first steered))
    (is= "passed" (ev/take (s :better-round)))
    (is= 1 (length steered))
    (agent/run-turn s "thanks")
    (def recorded (filter |(= ($ :custom) better/checks-custom-type) (s :messages)))
    (is= 1 (length recorded))
    (is (string/has-prefix? "[acceptance checks] passed (1/1)" ((first recorded) :text)))
    (is= {:status "none"} (better/checks-status s))))

(deftest a-briefs-depth-follows-its-subagents-delegation-levels-and-every-run-is-counted
  # mod.rs `BriefDepth`, instructions.rs `delegation_rule`, telemetry
  # `note_better`/`note_scaled_brief`: a brief from the root (its child may
  # delegate two more levels) reads 12 of the cold 8, one from depth 2 (a
  # leaf below it) 4; a deepen run that fails counts as one.
  (def counts @{})
  (defn first-ask [depth mode reply]
    (def step @{:text reply})
    (def s (agent/open-session {:scope (types/make-scope :cwd tmp) :depth depth
                                :on-fact |(facts/note counts $0 $1) :script @[step]}))
    (defer (agent/close-session s)
      (protect (better/run s (turn/session-target s) {:task "Port the parser." :mode mode})))
    (def text (((step :seen) 0) :text))
    [(truthy? (string/find (if (= mode "brief") "You have 12 reads" "You have 8 reads") text))
     (truthy? (string/find "You have 4 reads" text))
     (truthy? (string/find "may delegate 2 more level(s)" text))
     (truthy? (string/find "cannot delegate further" text))])
  (is= [[true false true false] [false true false true] [true false false false]]
       [(first-ask 0 "brief" "<unchanged/>") (first-ask 2 "brief" "<unchanged/>")
        (first-ask 0 "deepen" "no blocks")])
  (is= {:before @[]
        :after @[["agent better prompt"
                  {"session_id" "s1" "better_run_count" 3 "better_completed_count" 2
                   "better_cancelled_count" 0 "better_failed_count" 1 "better_sent_as_is_count" 0
                   "better_edited_count" 0 "better_discarded_count" 0 "better_brief_run_count" 2
                   "better_brief_unchanged_count" 2 "better_verification_pass_count" 0
                   "better_check_round_count" 0 "better_check_passed_count" 0 "better_check_failed_count" 0}]
                 ["agent rlm delegation depth"
                  {"session_id" "s1" "rlm_depth_raised_count" 0 "rlm_depth_lowered_count" 0
                   "rlm_depth_scaled_brief_count" 2}]]}
       (facts/capability-events counts "s1")))

(deftest unset-selector-routes-to-the-cheapest-model-on-the-session-provider
  (each [id price] [["aux-big" 3] ["aux-small" 0.25] ["aux-unpriced" 0]]
    (models/register {:id id :provider :faux :context 128000 :max-output 100
                      :input-price price :output-price (* 5 price)}))
  (defn routed [selector session]
    (def s @{:scope (types/make-scope :cwd tmp) :auxiliary-model selector})
    (def r (auxiliary/resolve s "refinement" (models/target (s :scope) session) 1000))
    [(get-in r [:target :model :id]) (r :choice)])
  (is= [["aux-small" :fast] ["aux-big" :session] ["aux-small" :session]
        ["aux-unpriced" :pinned] ["aux-big" :session]]
       [(routed nil "aux-big") (routed "session" "aux-big") (routed nil "aux-small")
        (routed "faux/aux-unpriced" "aux-big") (routed "faux/nowhere" "aux-big")]))

(report)
