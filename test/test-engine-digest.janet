# Ported from pa-core session_engine/harness_digest.rs (render, fingerprint, delivery).
(use ./harness)
(import ../src/engine/digest :as digest)
(import ../src/agent :as agent)
(import ../src/types :as types)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-digest-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(def state [{:kind "memory" :name "pref" :text "user likes tabs\nsecond line"}
            {:kind "skill" :name "twice" :text "(defn twice [x] (* 2 x))"}])

(deftest the-digest-renders-each-kind-and-an-empty-state
  # Each entry is named with its store's scope, and subagent specs say how
  # one is spawned (ranking.rs format_harness_state_for_prompt).
  (is= "# Continual Harness State\n\nNo saved harness entries yet." (digest/render []))
  (is= (string "# Continual Harness State\n\n"
               "Local entries belong to this session; global entries persist across Prime Agent sessions.\n"
               "The entries below are compact summaries; read one whole with (harness-get kind name) when detail matters.\n\n"
               "memory: 2\n- [global:pref] user likes tabs\n- [local:pref] this run uses spaces\n\n"
               "skill: 1\n- [global:twice] (defn twice [x] (* 2 x))\n\n"
               "subagent: 1 (invoke a spec by turning it into a concise task prompt and spawning with"
               " (rlm-spawn \"<task>\" :name \"<worker>\"); it returns the child's answer)\n"
               "- [global:reviewer] Review a diff for missed tests.")
       (digest/render [;state {:kind "memory" :name "pref" :text "this run uses spaces" :scope "local"}
                       {:kind "subagent" :name "reviewer" :text "Review a diff for missed tests." :scope "global"}])))

(deftest the-fingerprint-follows-the-state-not-its-order
  (is= (digest/fingerprint state) (digest/fingerprint (reverse state)))
  (is (not= (digest/fingerprint state)
            (digest/fingerprint [(first state) {:kind "skill" :name "twice" :text "(defn twice [x] (+ x x))"}])))
  # The same entry in the session's own store is another state.
  (is (not= (digest/fingerprint state) (digest/fingerprint [(first state) (merge (state 1) {:scope "local"})]))))

(deftest a-digest-is-delivered-once-per-state
  (def msgs @[{:role :user :text "hi"}])
  (def row (digest/deliver msgs state))
  (is (string/has-prefix? digest/prefix (row :text)))
  (is (string/has-suffix? digest/suffix (row :text)))
  (is (nil? (digest/deliver msgs state)))
  (is (digest/deliver msgs (array/concat @[] state [{:kind "memory" :name "new" :text "x"}])))
  (is= 3 (length msgs))
  (is (nil? (digest/deliver @[] [])))
  (is (digest/deliver msgs [])))

(deftest a-turn-delivers-a-changed-state-before-its-prompt
  (def entries @[(first state)])
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp) :harness-state (fn [] entries)
            :script @[{:text "one"} {:text "two"} {:text "three"}]}))
  (defer (agent/close-session s)
    (agent/run-turn s "first")
    (agent/run-turn s "second")
    (array/push entries (state 1))
    (agent/run-turn s "third")
    (is= @["harness_digest" nil nil nil nil "harness_digest" nil nil]
         (map |($ :custom) (s :messages)))))

(deftest a-delivered-digest-offers-the-entries-it-lists
  # Five memories: the digest lists three (the prompt's terms rank "deploy"
  # first), and the reuse ledger hears those three offered, no others.
  (def entries (map |{:kind "memory" :name (string "m" $) :text (string "note " $)} (range 4)))
  (def entries [;entries {:kind "memory" :name "m9" :text "the deploy runbook"}])
  (def offered (ev/chan 1))
  (def s (agent/open-session {:scope (types/make-scope :cwd tmp) :harness-state (fn [] entries)
                              :script @[{:text "done"}]}))
  (put s :note-reuse (fn [event keys] (ev/give offered [event keys])))
  (defer (agent/close-session s)
    (agent/run-turn s "check the deploy")
    (is= [:offered @["harness/memory/m9" "harness/memory/m0" "harness/memory/m1"]]
         (ev/with-deadline 10 (ev/take offered)))))

(report)
