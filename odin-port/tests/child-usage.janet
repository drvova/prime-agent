# A subagent's usage is billed to its parent (Rust: session_engine/rlm_usage.rs): a turn's
# result counts the children that settled during it, and a settle counts every wake turn.
# The fixture model "metered" reports 10 input and 1 output token per call.
(def port (or (os/getenv "PRIME_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def root (string (or (os/getenv "TMPDIR") "/tmp") "/prime-child-usage-" (os/time) "-" (math/floor (* 1e9 (math/random)))))

(do
(def server (os/spawn [(os/getenv "PRIME_ODIN") "agent/json.janet" "tests/http-server.janet"] :p))
(defer (do (os/proc-kill server) (os/proc-wait server) (os/rmdir root))
  (var ready false)
  (for attempt 0 200
    (unless ready
      (set ready (= 200 ((http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)))
      (unless ready (os/sleep 0.025))))
  (assert ready "fixture server did not start")
  (os/mkdir root)
  (def registry (standard-registry))
  (define-provider registry {:id :script :protocol :openai-chat :endpoint (string origin "/script")
                             :credential "PRIME_TEST_KEY"})
  (def service (new-daemon {:registry registry}))
  (var opened 0)
  (defn agent []
    (open-session service (string "s" (++ opened))
                  {:registry registry :provider :script :model "metered" :root root :access :write :steps 4}
                  (fn [] nil)))
  (defn assistant-entries [a]
    (length (filter |(= :assistant (get-in $ [:message :role])) ((a :context) :history))))

  # Without children: a turn is its own calls (a cell, then the answer).
  (let [a (agent)]
    (defer ((a :close))
      (def r ((a :run) "RUN:(+ 1 2)"))
      (assert (= :complete (r :status)))
      (assert (= 20 (get-in r [:usage :input])) (string/format "%q" (r :usage)))))

  # A task list: both children (2 calls each) settle inside the cell and are billed to the
  # turn that ran it (2 calls of its own).
  (let [a (agent)]
    (defer ((a :close))
      (def r ((a :run) `RUN:(length (rlm-spawn [{:name "a" :prompt "RUN:1"} {:name "b" :prompt "RUN:2"}]))`))
      (assert (= :complete (r :status)))
      (assert (= 60 (get-in r [:usage :input])) (string/format "%q" (r :usage)))
      (assert (= 6 (get-in r [:usage :output])))
      # Billed once: the next turn has no child usage left.
      (assert (= 10 (get-in ((a :run) "hello") [:usage :input])))))

  # The real-model `subagents` task's flow (bench/real.py): one cell spawns three children as
  # a task list with a timeout, each child runs a cell and answers, the cell prints the
  # answers, then the parent answers. The turn's cost (what `run` prints) is every call's,
  # the children's included; the parent's own log entries price only its own calls (the
  # children's are in their child sessions), so the harness must not take their sum as the
  # agent's figure.
  (define-models registry :script {"metered" {:cost [1 2 0 0]}})
  (let [a (agent)
        call (+ (* 10 1e-6) (* 1 2e-6))]
    (defer ((a :close))
      (def r ((a :run) (string "RUN:(def rows (rlm-spawn [{:name \"roman\" :prompt \"RUN:(+ 1 2)\"}"
                               " {:name \"luhn\" :prompt \"RUN:(+ 3 4)\"} {:name \"wrap\" :prompt \"RUN:(+ 5 6)\"}]"
                               " :timeout-ms 600000))"
                               " (each r rows (print (r :name) \" \" (r :status) \" \" (r :answer-text)))")))
      (assert (= :complete (r :status)))
      (assert (= 80 (get-in r [:usage :input])) (string/format "%q" (r :usage)))
      (assert (< (math/abs (- (* 8 call) (get-in r [:usage :cost :total]))) 1e-12) (string/format "%q" (r :usage)))
      (def own (sum (keep |(get-in $ [:meta :usage :cost :total]) ((a :context) :history))))
      (assert (< (math/abs (- (* 2 call) own)) 1e-12) (string/format "own log cost %q" own))
      # Billed once: the next turn is its own call only.
      (def next ((a :run) "hello"))
      (assert (< (math/abs (- call (get-in next [:usage :cost :total]))) 1e-12) (string/format "%q" (next :usage)))))

  # One child waited for in the cell: billed to that turn, and its notice keeps its usage.
  (let [a (agent)]
    (defer ((a :close))
      (def r ((a :run) `RUN:(get (job-wait (rlm-spawn "RUN:(+ 2 2)" :name "w") 30) :status)`))
      (assert (= :complete (r :status)))
      (assert (= 40 (get-in r [:usage :input])) (string/format "%q" (r :usage)))
      (def notice (find |(get-in $ [:meta :child]) ((a :context) :history)))
      (assert (= 20 (get-in notice [:meta :usage :input])) (string/format "%q" (notice :meta)))))

  # rlm-query's call and a better helper's are billed to the turn whose cell made them.
  (let [a (agent)]
    (defer ((a :close))
      (def r ((a :run) `RUN:(rlm-query "hello")`))
      (assert (= :complete (r :status)))
      (assert (= 30 (get-in r [:usage :input])) (string/format "%q" (r :usage)))
      (def r ((a :run) `RUN:(get (job-wait (rlm-spawn "RUN:(+ 2 2)" :name "w" :better true) 30) :status)`))
      (assert (= :complete (r :status)))
      (assert (= 50 (get-in r [:usage :input])) (string/format "better: %q" (r :usage)))))

  # A child the session's close stops: the close returns what it spent.
  (let [a (agent)]
    (var closed nil)
    (defer (set closed ((a :close)))
      (def r ((a :run) `RUN:(get (rlm-spawn "RUN:(while true)" :name "spin") :name)`))
      (assert (= :complete (r :status)))
      (assert (= 20 (get-in r [:usage :input])) (string/format "%q" (r :usage)))
      (ev/sleep 0.5)
      (assert (= 1 ((a :children-running))) "the child still runs its cell"))
    (assert (= 10 (get closed :input)) (string/format "closed: %q" closed)))

  # A child left running: the turn and the settle after it together bill every call, the
  # child's included, whichever of them it settled in; the settle counts all its wake turns.
  (let [a (agent)]
    (defer ((a :close))
      (def r ((a :run) `RUN:(get (rlm-spawn "RUN:(+ 2 2)" :name "bg") :name)`))
      (assert (= :complete (r :status)))
      (def woken ((a :settle)))
      (assert woken "the child's notice wakes the session")
      (assert (= (+ 20 (* 10 (assistant-entries a))) (+ (get-in r [:usage :input]) (get-in woken [:usage :input])))
              (string/format "%q %q %d" (r :usage) (woken :usage) (assistant-entries a)))))))
(print "Child usage fixtures passed")
