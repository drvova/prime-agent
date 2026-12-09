# Ported from pa-core session_engine/loop_guard/tests.rs: the session's side
# of the loop guard.
(use ./harness)
(import ../src/agent :as agent)
(import ../src/types :as types)
(import ../src/engine/retry :as retry)
(import ../src/engine/loop-guard :as loop-guard)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-loop-guard-" (os/time) "-" (math/floor (* 1000 (os/clock)))))
(os/mkdir tmp)

(def looped "provider: Model output started repeating itself (repetition_loop): \"again\" x40; cut after 4096 streamed bytes")

(defn session [script]
  (agent/open-session {:scope (types/make-scope :cwd tmp) :script script :retry-base 0.001}))

(deftest a-looping-stream-is-retried-once-with-the-nudge
  (def retried @{:error looped})
  (def s (session @[@{:error looped} retried @{:text "A third attempt."}]))
  (defer (agent/close-session s)
    (throws (agent/run-turn s "Fix the loader.") "(repetition_loop)")
    # The retry carried the nudge on the prompt's row; the saved conversation did not.
    (is= @[{:role :user :text (string "Fix the loader.\n\n" retry/repetition-nudge)}]
         (map |(table/to-struct $) (retried :seen)))
    (is= "Fix the loader." (get-in s [:messages 0 :text]))
    # A third request is never made.
    (is= 1 (length (s :script)))))

(deftest a-retried-loop-that-recovers-answers
  (def s (session @[@{:error looped} @{:text "Done."}]))
  (defer (agent/close-session s)
    (is= {:text "Done." :steps 1 :stop :answered} (agent/run-turn s "go"))))

(deftest a-repeated-cell-is-nudged-on-its-third-round
  (def poll "(+ 1 1)")
  (def s (session @[{:code poll} {:code poll} {:code poll} {:text "ok"}]))
  (defer (agent/close-session s)
    (agent/run-turn s "poll")
    (def results (filter |(= ($ :role) :tool) (s :messages)))
    (is= @["2" "2"
          (string "2\n\n" loop-guard/guard-tag " This is round 3 in a row calling `eval` with identical arguments. If its result is not changing, do not run it again unchanged: change the input or take a different approach.")]
         (map |($ :text) results))))

(deftest the-sixth-identical-cell-with-an-identical-result-ends-the-turn
  # Interleaved with another cell, so no three rounds are in a row: only the
  # identical-result count stops it.
  (def s (session @[;(mapcat (fn [_] [{:code "(+ 1 1)"} {:code "(+ 2 2)"}]) (range 6)) {:text "never"}]))
  (defer (agent/close-session s)
    (def r (agent/run-turn s "spin"))
    (is= {:text "" :steps 11 :stop :loop-guard} r)
    (is (string/has-suffix? "so the loop was cut here. Do not run it again unchanged: say what is blocking you, or take a different approach."
                            ((last (s :messages)) :text)))))

(deftest polling-that-makes-progress-is-never-cut
  (def s (session @[{:code "(var counter 0)"} ;(map (fn [_] {:code "(++ counter)"}) (range 7)) {:text "done"}]))
  (defer (agent/close-session s)
    (def r (agent/run-turn s "count"))
    (is= :answered (r :stop))))

(report)
