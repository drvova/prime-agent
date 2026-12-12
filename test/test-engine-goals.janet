# Ported from pa-core goals.rs, session_engine/goal_driver/tests.rs and goal_judge/tests.rs.
(use ./harness)
(import ../src/engine/goals :as goals)
(import ../src/agent :as agent)
(import ../src/types :as types)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-goals-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(deftest a-goal-starts-validated-and-only-one-at-a-time
  (def g (goals/make-goal))
  (throws (goals/start g "  ") "Goal objective must not be empty.")
  (throws (goals/start g "x" :token-budget 0) "Goal token budget must be a positive integer.")
  (throws (goals/start g "x" :max-cost-usd -1) "Goal max_cost_usd must be a positive number.")
  (throws (goals/start g "x" :verify "vibes") "Goal verify must be")
  (goals/start g " ship it " :token-budget 1000)
  (is= ["active" "ship it" 1000] [(g :status) (g :objective) (g :token-budget)])
  (throws (goals/start g "another") "a goal is already active")
  (put g :status "complete")
  (goals/start g "another")
  (is= ["active" 0] [(g :status) (g :tokens-used)]))

(deftest usage-is-charged-and-a-budget-limits-the-goal-once
  (def g (goals/make-goal))
  (goals/start g "ship it" :token-budget 100)
  (is= nil (goals/charge g {:input 30 :output 20} 0))
  (def note (goals/charge g {:input 40 :output 20} 0))
  (is (string/has-prefix? "[goal: budget-limit]\n\nThe active thread goal has reached its token budget." note))
  (is= ["budget_limited" 110] [(g :status) (g :tokens-used)])
  (is= nil (goals/charge g {:input 1 :output 1} 0))
  (is= {:goal-id (g :goal-id) :objective "ship it" :status "budget_limited" :token-budget 100
        :tokens-used 110 :time-used-seconds 0 :created-at (g :created-at)}
       ((goals/response g) :goal)))

(deftest the-dollar-cap-stops-the-goal
  (def g (goals/make-goal))
  (goals/start g "ship it" :max-cost-usd 0.5)
  (goals/charge g {} 0.3)
  (is (string/find "reached its cost cap" (goals/charge g {} 0.3)))
  (is= "budget_limited" (g :status)))

(deftest continuations-are-counted-as-sent-and-carry-the-gap-once
  (def g (goals/make-goal))
  (goals/start g "ship <it>")
  (put g :verification-gap "tests fail")
  (is (goals/continuation-due? g {:text "progress" :calls []}))
  # Owed is not sent: nothing is counted until the continuation is minted.
  (is= 0 (g :continuations-used))
  (def first-text (goals/mint g))
  (is (string/find "<objective>\nship &lt;it&gt;\n</objective>" first-text))
  (is (string/find "<verification_gap>\ntests fail\n</verification_gap>" first-text))
  (is (not (string/find "verification_gap" (goals/mint g))))
  (is= 2 (g :continuations-used)))

(deftest no-output-turns-count-to-the-cap
  (def g (goals/make-goal))
  (goals/start g "ship it")
  (is (goals/continuation-due? g {:text "" :calls []}))
  (is (goals/continuation-due? g {:text "  " :calls []}))
  (is= false (goals/continuation-due? g {:text "" :calls []}))
  (is= ["error" goals/no-progress-reason nil] [(g :status) (g :last-reason) (goals/mint g)]))

(deftest an-errored-turn-fails-the-goal
  (def g (goals/make-goal))
  (goals/start g "ship it")
  (goals/fail g "provider down")
  (is= ["error" "provider down"] [(g :status) (g :last-error)]))

(deftest the-completion-report-names-what-was-used
  (def g (goals/make-goal))
  (goals/start g "ship it" :token-budget 100 :max-cost-usd 2)
  (goals/charge g {:input 10 :output 5} 0.25)
  (put g :status "complete")
  (is= "Goal achieved. Report final budget usage to the user: tokens used: 15 of 100; cost used: $0.2500 of $2."
       ((goals/response g true) :completion-budget-report)))

(def corpus "src/parse.janet:42 (defn parse ...)\n`12 passed, 0 failed`\n")

(deftest a-met-verdict-needs-verifiable-evidence
  (is= {:met true} (goals/parse-judge-reply "VERDICT: MET\nEVIDENCE:\n- `12 passed, 0 failed` supports tests" corpus))
  (is= {:met true} (goals/parse-judge-reply "VERDICT: MET\nEVIDENCE:\n- src/parse.janet:42 supports the parser" corpus))
  (is (string/find "without citing evidence"
                   ((goals/parse-judge-reply "VERDICT: MET\nEVIDENCE:\n- `all tests are green now` supports tests" corpus) :gap)))
  (is (string/find "without citing evidence"
                   ((goals/parse-judge-reply "VERDICT: MET\nEVIDENCE:\n- it works" corpus) :gap))))

(deftest a-not-met-verdict-carries-its-gap
  (is= {:gap "the docs are not updated"}
       (goals/parse-judge-reply "VERDICT: NOT MET\nEVIDENCE:\n- none\nGAP: the docs are not updated" corpus))
  (is= {:gap "the judge reply had no VERDICT line"} (goals/parse-judge-reply "looks fine" corpus)))

(deftest the-corpus-never-holds-the-models-own-words
  (is= "go\nresult" (goals/evidence-corpus [{:role :user :text "go"} {:role :assistant :text "I fixed it"}
                                          {:role :tool :id "a" :text "result"}])))

(deftest a-goal-is-continued-until-a-checked-completion
  (def events @[])
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp)
            :script @[{:code `(goal :start "write done.txt" :check "test -f done.txt")`}
                      {:text "Started."}
                      {:code `(goal :complete true)`}
                      {:code `(fs-write "done.txt" "yes")`}
                      {:code `(goal :complete true)`}
                      {:text "Finished."}]}))
  (defer (agent/close-session s)
    (is= {:text "Finished." :steps 6 :stop :answered} (agent/run-turn s "go"))
    (def results (map |($ :text) (filter |(= ($ :role) :tool) (s :messages))))
    (is (string/find ":passed false" (results 1)))
    (is (string/find "the check `test -f done.txt` exited 1" (results 1)))
    (is (string/find ":passed true" (results 3)))
    (is= 1 (length (filter |(= ($ :custom) "goal_context") (s :messages))))
    (is= "complete" (get-in s [:goal :status]))))

(deftest a-judge-must-cite-evidence
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp)
            :script @[{:code `(goal :start "say hello" :verify "judge")`}
                      {:code `(goal :complete true)`}
                      {:text "VERDICT: MET\nEVIDENCE:\n- I said it\n"}
                      {:code `(string "hello" " world, verified")`}
                      {:code `(goal :complete true)`}
                      {:text "VERDICT: MET\nEVIDENCE:\n- `hello world, verified` supports saying hello\n"}
                      {:text "Done."}]}))
  (defer (agent/close-session s)
    (is= "Done." ((agent/run-turn s "go") :text))
    (def results (map |($ :text) (filter |(= ($ :role) :tool) (s :messages))))
    (is (string/find "without citing evidence" (results 1)))
    (is (string/find ":passed true" (results 3)))
    (is= "complete" (get-in s [:goal :status]))))

(deftest an-answer-without-output-continues-after-a-doubling-backoff
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp) :goal-backoff-base 0.2
            :script @[{:code `(goal :start "finish")`} {:text ""} {:text ""}
                      {:code `(goal :complete true)`} {:text "Done."}]}))
  (defer (agent/close-session s)
    (def t0 (os/clock :monotonic))
    (is= "Done." ((agent/run-turn s "go") :text))
    # 0.2 s after the first empty answer, 0.4 s after the second.
    (is (>= (- (os/clock :monotonic) t0) 0.6))
    (is= "complete" (get-in s [:goal :status]))))

(report)
