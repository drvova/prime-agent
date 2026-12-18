# Subagents and model queries from cells, end to end over the native transport with a
# prompt-driven fixture model (see scripted-turn in tests/http-server.janet).
(def port (or (os/getenv "PRIME_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def root (string (or (os/getenv "TMPDIR") "/tmp") "/prime-sub-" (os/time) "-" (math/floor (* 1e9 (math/random)))))

(def server (os/spawn [(os/getenv "PRIME_ODIN") "agent/json.janet" "tests/http-server.janet"] :p))
(defer (do (os/proc-kill server) (os/proc-wait server)
         (each f (or (os/dir root) []) (os/rm (string root "/" f))) (os/rmdir root))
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
  (defn agent [&opt config]
    (open-agent (merge {:registry registry :provider :script :model "m" :root root :access :write
                        :steps 4} (or config {}))))
  (defn answer [config prompt]
    (def a (agent config))
    (defer ((a :close))
      (def result ((a :run) prompt))
      [(result :status) (text-of (get-in result [:message :content]))]))

  # A query goes to the model alone and its answer becomes the cell's value.
  (assert (deep= [:complete "saw: echo: hello"] (answer nil `RUN:(rlm-query "hello")`)))

  # A child runs its own turn (here, its own cell) and reports its answer.
  (assert (deep= [:complete `saw: @{:answer "saw: 3" :name "kid" :status "done"}`]
                 (answer nil `RUN:(rlm-spawn "RUN:(+ 1 2)" :name "kid")`)))
  (def [_ rows] (answer nil `RUN:(map |($ :status) (rlm-spawn [{:name "a" :prompt "x"} {:name "a" :prompt "y"} {:name "b"}]))`))
  (assert (= `saw: @["done" "refused" "refused"]` rows))

  # A list of children runs concurrently: each child's model call is held by the fixture
  # until the other's has arrived.
  (def [_ paired] (answer nil `RUN:(map |($ :answer) (rlm-spawn [{:name "a" :prompt "x" :model "pair"} {:name "b" :prompt "y" :model "pair"}]))`))
  (assert (= `saw: @["together" "together"]` paired) paired)

  # Children's cells overlap as well: each child's cell waits, in a native command, for a
  # file the other's creates.
  (defn waiting-child [mine theirs]
    {:name mine
     :prompt (string/format "RUN:((bash %j) :output)"
                            (string "touch " mine "; i=0; until [ -e " theirs " ]; do i=$((i+1)); "
                                    "[ $i -gt 400 ] && exit 1; sleep 0.01; done; echo met"))})
  (def [_ cells] (answer {:access :shell}
                         (string/format "RUN:(map |($ :answer) (rlm-spawn %j))"
                                        @[(waiting-child "ca" "cb") (waiting-child "cb" "ca")])))
  (assert (= 2 (length (string/find-all "saw: met" cells))) cells)

  # Children have the parent's reach, never more, and stop at the depth limit.
  (def [_ write-child] (answer {:access :read} `RUN:((rlm-spawn "RUN:(fs-write \"made\" \"x\")" :name "w") :answer)`))
  (assert (string/find "may not write" write-child) write-child)
  (assert (nil? (os/stat (string root "/made"))))
  (def [_ deep] (answer {:max-depth 1} `RUN:((rlm-spawn "RUN:(rlm-spawn \"x\" :name \"g\")" :name "c") :answer)`))
  (assert (string/find "unknown capability request" deep) deep)

  # A child keeps neither the parent's durable log nor its checkpoint store.
  (def log (string root "/parent.jdn"))
  (def [_ own] (answer {:log log :checkpoints (string root "-store")}
                       `RUN:((rlm-spawn "RUN:(checkpoint)" :name "c") :answer)`))
  (assert (string/find "need a saved session" own) own)
  (assert (= 4 (length ((open-context log) :history))) "only the parent's turn is in its log")

  # A child stops at the cell's deadline instead of outliving it.
  (def a (agent))
  (defer ((a :close))
    (def started (os/clock :monotonic))
    (def reply (eval-cell (a :session) `((rlm-spawn "RUN:(os/sleep 3)" :name "slow") :status)` 2))
    (assert (= "timeout" (reply :value)) (string/format "%q" reply))
    (assert (< (- (os/clock :monotonic) started) 2.5) "the child ends within the parent cell's time"))
  (print "Subagent fixtures passed"))
