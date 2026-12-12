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

(deftest the-coalescer-sends-the-leading-edge-and-merges-the-rest
  # wire_events tests: the leading edge at once, the rest merged until a
  # full interval passed, a direct frame sending the parked text ahead of it.
  (var now 0)
  (def sent @[])
  (def c (wire/make-coalescer |(array/push sent $) :clock (fn [] now)))
  (is= nil (wire/coalesce c {:type "text" :delta "The "}))
  (is= 50 (wire/coalesce c {:type "text" :delta "Thames "}))
  (wire/coalesce c {:type "text" :delta "flows" :contextUsage {:tokens 9}})
  (set now 49)
  (is= 1 (wire/flush-due c))
  (set now 50)
  (is= nil (wire/flush-due c))
  (wire/coalesce c {:type "text" :delta "!"})
  (wire/coalesce c {:type "call" :id "c1"})
  (is= @[{:type "text" :delta "The "} {:type "text" :delta "Thames flows" :contextUsage {:tokens 9}}
         {:type "text" :delta "!"} {:type "call" :id "c1"}]
       sent))

(deftest the-flush-interval-shortens-while-subscribers-keep-up-and-backs-off-on-lag-or-drops
  (def p (wire/make-pacer 0))
  (def intervals @[(wire/pacer-interval p)])
  (var now 0)
  (each [backlog dropped] [[0 0] [0 0] [80 0] [0 0] [0 5] [0 5]]
    (+= now 1000)
    (wire/pacer-observe p backlog dropped now)
    (array/push intervals (wire/pacer-interval p)))
  (is= @[50 45 41 83 71 100 83] intervals))

(os/execute ["rm" "-rf" tmp] :p)
(report)
