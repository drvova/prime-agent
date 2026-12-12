# Refinement passes (ported from pa-core refinement/{planner,executor,mod}.rs):
# proposal parsing, edit validation and application, the planning-race
# refusal, rollback, request fitting, the review gate, and a session's
# `refine` running once its turn has ended, off the turn's path, committed at
# the next idle boundary.
(use ./harness)
(import ../src/refinement :as refinement)
(import ../src/engine/auto_refine :as auto-refine)
(import ../src/engine/refine_flight :as refine-flight)
(import ../src/kernel/facts :as facts)
(import ../src/log :as log)
(import ../src/agent :as agent)
(import ../src/types :as types)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-refinement-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(var n 0)
(defn fresh [] (log/open (string tmp "/s" (++ n) ".wal")))
(defn memory-edit [action id &opt title content] {:action action :kind "memory" :id id :title title :content content})
(defn proposal [& edits] {:summary "s" :rationale "r" :expectedOutcome "o" :edits edits})
(defn outcomes [result] (map |[($ :id) ($ :applied) ($ :error)] (result :appliedEdits)))
# A session's own entries (continual/local-prefix "s").
(def local "harness-local/s/")

(deftest replies-parse-and-truncation-is-diagnosed
  (is= @["ok" "fenced" "sliced" "Refined continual harness state"]
       (map |((refinement/parse-proposal $) :summary)
            [`{"summary":"ok","edits":[]}` "```json\n{\"summary\":\"fenced\"}\n```"
             "Here you go:\n{\"summary\":\"sliced\"}\nAll set." `{"edits":[1,{"action":"create"}]}`]))
  (is= [refinement/truncated-json-error "Refiner did not return a JSON object" "Refiner did not return a JSON object"
        @[{:action "create"}]]
       [(throws (refinement/parse-proposal `{"summary":"cut","edits":[{"action":"cre`))
        (throws (refinement/parse-proposal "no json here"))
        (throws (refinement/parse-proposal "[1]"))
        ((refinement/parse-proposal `{"edits":[1,{"action":"create"}]}`) :edits)]))

(deftest edits-are-validated
  (is= @["unsupported action" "unsupported kind" "base system prompt is not editable" "update requires id"
         "create requires title and content" nil]
       (map |(refinement/validate-edit $ ($ :id))
            [{:kind "memory"} {:action "create" :kind "tool"}
             {:action "update" :kind "prompt" :id "base_system_prompt" :title "t" :content "c"}
             {:action "update" :kind "memory" :title "t" :content "c"}
             {:action "create" :kind "memory" :title "t"}
             {:action "delete" :kind "memory" :id "m"}])))

(deftest a-proposal-applies-and-is-recorded-then-rolled-back
  (def st (fresh))
  (log/put-key st "harness/memory/old" {:kind "memory" :name "old" :text "stale"})
  (def r (refinement/apply-proposal st "harness/" (proposal {:action "create" :kind "memory" :title "Dev Port!" :content "8080"}
                                                 (memory-edit "update" "old" "Old" "fresh")
                                                 (memory-edit "delete" "missing")
                                                 (memory-edit "create" "old" "x" "y"))
                                    "refine_1"))
  (def created (log/get-key st "harness/memory/dev_port"))
  (def updated (log/get-key st "harness/memory/old"))
  (def recorded (log/get-key st "harness/refinement/refine_1"))
  (is= [@[["dev_port" true nil] ["old" true nil] ["missing" false "entry not found"] ["old" false "entry already exists"]]
        ["8080" "refine" 1 "fresh" 1 "general"]
        "s (create memory:dev_port, update memory:old)\nEvidence: r\nExpected outcome: o"
        "s\n- create memory [global:dev_port] Dev Port!: 8080\n- update memory [global:old] Old: fresh"]
       [(outcomes r) [(created :text) (created :source) (created :version) (updated :text) (updated :version) (updated :path)]
        (recorded :text) (refinement/notice-body r)])
  (def back (refinement/run st [] {:context 100000 :max-output 4096} (fn [&] (error "no model call for a rollback"))
                            :rollback "refine_1"))
  (is= [@[["old" true nil] ["dev_port" true nil]] nil "stale" "refine_1" 2]
       [(outcomes back) (log/get-key st "harness/memory/dev_port") (get (log/get-key st "harness/memory/old") :text)
        (back :rollbackOf) (length (refinement/history st))])
  (throws (refinement/run st [] {:context 100000 :max-output 4096} (fn [&] nil) :rollback "refine_none")
          "Refinement refine_none not found"))

(deftest a-pass-tells-the-reuse-ledger-what-it-created-and-deleted
  (def st (fresh))
  (log/put-key st "harness/memory/old" {:kind "memory" :name "old" :text "stale"})
  (log/put-key st "harness/memory/gone" {:kind "memory" :name "gone" :text "x"})
  (def heard @[])
  (refinement/apply-proposal st "harness/" (proposal (memory-edit "create" "new" "New" "n")
                                          (memory-edit "update" "old" "Old" "fresh")
                                          (memory-edit "delete" "gone"))
                             "refine_2" :note (fn [event keys] (array/push heard [event keys])))
  (is= @[[:created ["harness/memory/new"]] [:forget ["harness/memory/gone"]]] heard))

(deftest an-entry-changed-while-planning-is-not-overwritten
  (def st (fresh))
  (log/put-key st "harness/memory/m" {:kind "memory" :name "m" :text "before"})
  (def ask (fn [_ _ _]
             (log/put-key st "harness/memory/m" {:kind "memory" :name "m" :text "changed by the session"})
             {:text (json/encode-string {:summary "s" :edits [{:action "update" :kind "memory" :id "m" :title "M" :content "refined"}
                                                             {:action "create" :kind "memory" :id "n" :title "N" :content "new"}]})
              :stop :stop}))
  (def r (refinement/run st [{:role :user :text "hi"}] {:context 100000 :max-output 4096} ask :global true))
  (is= [@[["m" false "entry changed during refinement planning"] ["n" true nil]] "changed by the session"]
       [(outcomes r) (get (log/get-key st "harness/memory/m") :text)]))

(deftest a-request-is-fitted-to-the-window-from-the-front
  (def conversation (string/repeat "x" 5000))
  (def [max-tokens prompt] (refinement/fit-request {:context 4000 :max-output 1000} "sys" conversation
                                                   |(string "<c>" $ "</c>") 32000))
  (is= [true true true]
       [(string/has-prefix? "<c>[Earlier conversation omitted" prompt)
        (<= (+ 3 1024 (length prompt)) (- 4000 1000))
        (= max-tokens (min 1000 (- 4000 (+ 3 1024 (length prompt)))))])
  (throws (refinement/fit-request {:context 1000 :max-output 1000} (string/repeat "s" 2000) "" |$ 100)
          "leaves no room for output")
  (throws (refinement/plan (fresh) [] {:context 100000 :max-output 4096} (fn [_ _ _] {:text "{" :stop :length}) :local local)
          "Refinement failed: the model hit its output limit"))

(deftest the-review-gate-reads-its-verdict
  (def ask (fn [system _ _] {:text `{"shouldRefine": true, "instructions": "note the port"}` :stop :stop}))
  (is= {:should-refine true :rationale "No rationale provided." :instructions "note the port"}
       (refinement/review (fresh) [] {:context 100000 :max-output 4096} ask "compaction" 3)))

(deftest a-session-refines-once-its-turn-ends
  (def st (fresh))
  (def events @[])
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp)
            :harness-store st :harness-local local
            :on-event |(when (= ($ :type) :refinement) (array/push events $))
            :script @[{:code `(refine :instructions "remember the port")`}
                      {:text "Noted."}
                      {:text (json/encode-string {:summary "Keep the port" :rationale "the user said so"
                                                  :edits [{:action "create" :kind "memory" :id "port" :title "Port" :content "8080"}]})}]}))
  (defer (agent/close-session s)
    (def r (agent/run-turn s "the dev port is 8080"))
    (refine-flight/settle s)
    (def notice (last (s :messages)))
    (is= ["Noted." "8080" "refinement_notice" 1 true]
         [(r :text) (get (log/get-key st (string local "harness/memory/port")) :text) (notice :custom) (length events)
          (string/has-prefix? "[refinement: refine_" (notice :text))])))

(deftest a-pass-edits-the-sessions-own-store-unless-global
  # session_engine/refine.rs prepare_refinement: a local pass plans over the
  # merged state and writes the session's store; `global: #t` plans over and
  # writes the cross-session one; a session with no store of its own refuses
  # a local pass; a rollback edits the store its pass edited.
  (defn pass [id content]
    @{:text (json/encode-string {:summary id :rationale "r"
                                :edits [{:action "create" :kind "memory" :id id :title id :content content}
                                        # The overview's display prefix names the bare id.
                                        {:action "update" :kind "memory" :id "global:shared" :title "Shared" :content content}]})})
  (def st (fresh))
  (log/put-key st "harness/memory/shared" {:kind "memory" :name "shared" :text "cross-session"})
  (def local-pass (pass "mine" "session only"))
  (def global-pass (pass "ours" "everywhere"))
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp) :harness-store st :harness-local local
            :script @[{:code `(refine)`} {:text "a"} local-pass
                      {:code `(refine :global true)`} {:text "b"} global-pass]}))
  (defer (agent/close-session s)
    (agent/run-turn s "one")
    (refine-flight/settle s)
    (agent/run-turn s "two")
    (refine-flight/settle s)
    (def recorded (refinement/history st local))
    (def [mine ours] (map |($ :id) recorded))
    (is= [@[(string local "harness/memory/mine") (string local "harness/refinement/" mine)]
          @["harness/memory/ours" "harness/memory/shared" (string "harness/refinement/" ours)]
          "everywhere" @["local" "global"]
          # The local pass could not update the global entry: it saw it only as context.
          @[["mine" true nil] ["shared" false "entry not found"]]
          true true]
         [(sort (log/keys-with-prefix st local)) (sort (log/keys-with-prefix st "harness/"))
          (get (log/get-key st "harness/memory/shared") :text)
          (map |($ :scope) recorded)
          (outcomes (first recorded))
          (truthy? (string/find "- [global:shared] shared (general, v1): cross-session" ((first (local-pass :seen)) :text)))
          (truthy? (string/find "Requested refinement scope: global." ((first (global-pass :seen)) :text)))]))
  # A rollback of the local pass edits the session's store.
  (def back (refinement/run st [] {:context 100000 :max-output 4096} (fn [&] (error "no model call"))
                            :rollback ((first (refinement/history st local)) :id) :local local))
  (is= ["local" nil "everywhere"]
       [(back :scope) (log/get-key st (string local "harness/memory/mine")) (get (log/get-key st "harness/memory/shared") :text)])
  # A session kept nowhere: its local pass is refused.
  (def kept-nowhere (agent/open-session {:scope (types/make-scope :cwd tmp) :harness-store (fresh)
                                         :script @[{:code `(refine)`} {:text "c"}]}))
  (defer (agent/close-session kept-nowhere)
    (agent/run-turn kept-nowhere "three")
    (refine-flight/settle kept-nowhere)
    (is= (string "[refinement failed]\n\n" refinement/local-required) ((last (kept-nowhere :messages)) :text))))

(deftest the-auto-refine-gates-arm-a-review-by-turns-or-a-compaction
  (is= nil (auto-refine/gates {:turnInterval 3}))
  (is= {:turn-interval 1 :compact true :cooldown-ms 1200000 :every-turn false :shared-prefix true}
       (auto-refine/gates {:enabled true :turnInterval 0}))
  (def g (auto-refine/gates {:enabled true :turnInterval 2 :cooldownMs 1000}))
  (def st (auto-refine/make-state))
  (is= [nil :turns] [(auto-refine/due st g 0) (auto-refine/due st g 0)])
  # Inside the cooldown after a review, a compaction waits; past it, it arms one.
  (put st :last-review-at 0)
  (put st :settled 0)
  (auto-refine/note-compaction st)
  (is= [nil :compaction] [(auto-refine/due st g 500) (auto-refine/due st g 1500)]))

(deftest an-approved-review-runs-a-pass-after-the-turn
  (def st (fresh))
  (def events @[])
  (def counts @{})
  (def pass-request @{:text (json/encode-string {:summary "Keep tabs" :rationale "said twice"
                                                 :edits [{:action "create" :kind "memory" :id "tabs" :title "Tabs" :content "use tabs"}]})})
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp)
            :harness-store st :harness-local local :auto-refine {:enabled true :everyTurn true}
            :on-fact |(facts/note counts $0 $1)
            :on-event |(when (= ($ :type) :refinement) (array/push events $))
            :script @[{:text "Done."}
                      {:text (json/encode-string {:shouldRefine true :rationale "a durable preference"})}
                      pass-request
                      {:text "Again."}
                      {:text (json/encode-string {:shouldRefine false :rationale "noise"})}]}))
  (defer (agent/close-session s)
    (is= "Done." ((agent/run-turn s "always use tabs") :text))
    (refine-flight/settle s)
    (is= ["use tabs" "refinement_notice" 1]
         [(get (log/get-key st (string local "harness/memory/tabs")) :text) ((last (s :messages)) :custom) (length events)])
    # The pass is told why the review approved it.
    (is (string/find "Automatic refine review triggered by turns." ((last (pass-request :seen)) :text)))
    # A declined review runs no pass.
    (agent/run-turn s "thanks")
    (refine-flight/settle s)
    (is= [1 "Again."] [(length events) ((last (s :messages)) :text)])
    # Its adoption counters: two turn reviews under everyTurn, three requests forked from the session's own.
    (is= ["agent auto refine" {"session_id" "sid" "auto_refine_compact_review_count" 0
                               "auto_refine_turn_review_count" 2 "auto_refine_every_turn_review_count" 2
                               "auto_refine_shared_prefix_round_count" 3 "auto_refine_standalone_round_count" 0}]
         (find |(= (first $) "agent auto refine") ((facts/capability-events counts "sid") :after)))))

(deftest a-round-on-the-session-model-forks-the-sessions-own-request
  # On the session's model the review and the pass are the session's request
  # with the refiner's prompt appended; `sharedPrefix: false` keeps them
  # standalone (session_engine/refine_prefix.rs).
  (defn round [shared-prefix]
    (def review @{:text (json/encode-string {:shouldRefine true :rationale "a durable preference"})})
    (def pass @{:text (json/encode-string {:summary "s" :rationale "r" :edits []})})
    (def s (agent/open-session
             {:scope (types/make-scope :cwd tmp)
              :harness-store (fresh) :harness-local local :auxiliary-model "session"
              :auto-refine {:enabled true :everyTurn true :sharedPrefix shared-prefix}
              :script @[{:text "Done."} review pass]}))
    (defer (agent/close-session s)
      (agent/run-turn s "always use tabs")
      (refine-flight/settle s)
      (map (fn [step] (map |[($ :role) (string/slice (get $ :text "") 0 (min 22 (length (get $ :text ""))))
                              (truthy? (string/find refinement/in-history (get $ :text "")))]
                           (step :seen)))
           [review pass])))
  (def forked @[[:user "always use tabs" false] [:assistant "Done." false] [:user "<refiner_instructions>" true]])
  (is= @[forked forked] (round true))
  (is= @[@[[:user "<trigger>\nturns; 1 ass" false]] @[[:user "<current_harness_state" false]]] (round false)))

(defn- until [pred]
  (ev/with-deadline 10 (while (not (pred)) (ev/sleep 0.005))))

(deftest a-pass-never-holds-its-turn-and-commits-at-the-next-idle-boundary
  # session_engine/refine.rs: the pass plans on a task of its own and its
  # commit reserves the agent idle, so it never lands inside a turn.
  (def st (fresh))
  (def pass @{:gate (ev/chan 1)
              :text (json/encode-string {:summary "Keep the port" :rationale "said so"
                                         :edits [{:action "create" :kind "memory" :id "port" :title "Port" :content "8080"}]})})
  (def second @{:gate (ev/chan 1) :text "Second."})
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp) :harness-store st :harness-local local
            :script @[{:code `(refine :instructions "remember the port")`} {:text "Noted."} pass second]}))
  (defer (agent/close-session s)
    # The turn answers while its pass is still waiting on its model.
    (is= "Noted." ((ev/with-deadline 10 (agent/run-turn s "the dev port is 8080")) :text))
    (until |(pass :seen))
    (def next-turn (ev/go (fn [] (agent/run-turn s "and next?")) nil (ev/chan 1)))
    (until |(second :seen))
    # The pass's plan arrives mid-turn: its commit waits for the turn's end.
    (ev/give (pass :gate) true)
    (until |(not (empty? (get s :idle-waiters @[]))))
    (ev/give (second :gate) true)
    (refine-flight/settle s)
    (is= @[[:user "and next?"] [:assistant "Second."] [:user "refinement_notice"]]
         (map |[($ :role) (or ($ :custom) ($ :text))] (slice (s :messages) -4)))
    (is= "8080" (get (log/get-key st (string local "harness/memory/port")) :text))))

(deftest a-pass-refuses-while-harness-refinements-are-off
  (def st (fresh))
  (def on @[true])
  (def pass @{:gate (ev/chan 1) :text (json/encode-string {:summary "s" :rationale "r"
                                                           :edits [{:action "create" :kind "memory" :id "m" :title "M" :content "x"}]})})
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp) :harness-store st :harness-local local :refinements-enabled |(first on)
            :script @[{:code `(refine)`} {:text "a"} {:code `(refine)`} {:text "b"} pass]}))
  (defer (agent/close-session s)
    (put on 0 false)
    (agent/run-turn s "one")
    (refine-flight/settle s)
    (def refused ((last (s :messages)) :text))
    # Turned off while the pass planned: the plan is discarded at its commit.
    (put on 0 true)
    (agent/run-turn s "two")
    (until |(pass :seen))
    (put on 0 false)
    (ev/give (pass :gate) true)
    (refine-flight/settle s)
    (is= [(string "[refinement failed]\n\n" refine-flight/disabled-error)
          (string "[refinement failed]\n\n" refine-flight/discarded-error) nil]
         [refused ((last (s :messages)) :text) (log/get-key st (string local "harness/memory/m"))])))

(os/execute ["rm" "-rf" tmp] :p)
(report)
