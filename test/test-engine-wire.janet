# Ported from pa-core session_engine/wire_events/tests.rs: the payloads a
# turn's events build, compared as one sequence.
(use ./harness)
(import ../src/engine/wire :as wire)
(import ../src/agent :as agent)
(import ../src/types :as types)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-wire-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(deftest the-context-usage-estimate-rides-the-next-text
  (def build (wire/make-builder))
  (is= {:type "text" :delta "a"} (build {:type :text :delta "a"}))
  (is (nil? (build {:type :context-usage :tokens 10 :context-window 100 :percent 10})))
  (is= {:type "text" :delta "b" :contextUsage {:tokens 10 :contextWindow 100 :percent 10}}
       (build {:type :text :delta "b"})))

(deftest a-turns-events-build-one-wire-sequence
  (def out @[])
  (def build (wire/make-builder))
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp)
            :on-event |(when-let [w (build $)] (array/push out w))
            :script @[{:text "on it" :code "(todo :set [{:text \"check\" :status \"done\"}])"} {:text "done"}]}))
  (defer (agent/close-session s)
    (agent/run-turn s "go")
    (is= @["text" "call" "todo_update" "result" "text"] (map |($ :type) out))
    (is= "done" (get-in out [2 :items 0 :status]))
    (is (get-in out [4 :contextUsage :tokens]))))

(report)
