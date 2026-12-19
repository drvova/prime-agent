# The context budget end to end (agent/context.janet; Rust's session_engine/compaction.rs):
# a whole agent (system prompt, tools, cells) against the fixture model "sized", which
# reports a prompt token per 3 request bytes, denser than the agent's chars/4 estimate.
# Proves that the estimate tracks the reported usage, that eviction starts at the budget,
# that one eviction lasts several turns (hysteresis) and leaves the prompt prefix
# byte-stable between evictions, and that hidden results are recalled exactly, also after
# the log is reopened.
(def port (or (os/getenv "PRIME_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def base (string (or (os/getenv "TMPDIR") "/tmp") "/prime-ctx-budget-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
(def log (string base "/session.jdn"))
(def budget 12000)
(def turns 24)

(defn fetch [path]
  (def body @"")
  (def r (http-stream {:url (string origin path) :method "GET"} (fn [_ chunk] (buffer/push body chunk) nil)))
  [(r :status) (string body)])

(def server (os/spawn [(os/getenv "PRIME_ODIN") "agent/json.janet" "tests/http-server.janet"] :p))
(defer (do (os/proc-kill server) (os/proc-wait server)
         (when (os/stat log) (os/rm log)) (when (os/stat base) (os/rmdir base)))
  (var ready false)
  (for attempt 0 200
    (unless ready
      (set ready (= 200 (first (try (fetch "/ready") ([_] [0])))))
      (unless ready (os/sleep 0.025))))
  (assert ready "fixture server did not start")
  (os/mkdir base)
  (fetch "/sized-log")
  (def registry (standard-registry))
  (define-provider registry {:id :script :protocol :openai-chat :endpoint (string origin "/script")
                             :credential "PRIME_TEST_KEY"})
  (def a (open-agent {:registry registry :provider :script :model "sized" :root base :access :read
                      :steps 4 :log log :context-budget budget}))
  (def ctx (a :context))
  # What the agent estimated as each request went out (after any eviction).
  (def estimates @[])
  (def call ((a :agent) :call))
  (put (a :agent) :call (fn [request on-event] (array/push estimates (estimate-context ctx (request-overhead (request :system) (request :tools)))) (call request on-event)))
  (defer ((a :close))
    (for i 0 turns
      (def r ((a :run) (string "RUN:(string/repeat \"turn " i " of the budget test. \" 100)")))
      (assert (= :complete (r :status)) (string/format "%q" r))))
  (def [status bodies-json] (fetch "/sized-log"))
  (assert (= 200 status))
  (def bodies (json-decode bodies-json))
  (assert (= (* 2 turns) (length bodies) (length estimates)))
  # Each request's prompt tokens, as the model reported them.
  (def real (seq [e :in (ctx :history) :when (= :assistant (get-in e [:message :role]))]
              (get-in e [:meta :usage :input])))
  (assert (= (length bodies) (length real)))
  (defn messages-of [body] ((json-decode body) :messages))
  (defn stubs [body] (count |(and (string? ($ :content)) (string/has-prefix? "[result hidden;" ($ :content)))
                            (messages-of body)))

  # The estimate tracks the reported usage: once a reply has reported it, the estimate is
  # that usage plus chars/4 of what came after: it falls short of what the model counts
  # next only by chars/4's error on the step since (here up to ~300 tokens; reported
  # usage carries no such error, however long the context grows).
  # Only the first request (no usage yet) is chars/4 throughout, its system prompt and
  # tools included.
  (assert (nil? (find |(and $ (> $ budget)) estimates)) "every request went out under the budget")
  (eachp [i est] estimates
    (when (and est (> i 0))
      (assert (<= 0 (- (real i) est) 350)
              (string/format "request %d: estimated %d, reported %d" i est (real i)))))
  (assert (< (* 0.6 (real 0)) (estimates 0) (real 0)) (string/format "the first estimate counts the system prompt and tools: %q of %d" (estimates 0) (real 0)))
  # The same anchored figure as the policy states it: the last reply's usage (input, cache
  # and output) plus chars/4 of the messages after it.
  (def last-reply (last (filter |(= :assistant (get-in $ [:message :role])) (ctx :history))))
  (assert (= (+ (real (- (length real) 1)) 4) (estimate-context ctx)))
  (assert (= (context-tokens (get-in last-reply [:meta :usage])) (estimate-context ctx)))

  # Eviction starts at the budget, not later: no request is sent past it by more than the
  # estimate's error on one step, while the context did come up to it.
  (def peak (max ;real))
  (assert (< peak (* 1.05 budget)) (string "peak " peak))
  (assert (> peak (* 0.85 budget)) (string "the context never came near the budget: " peak))

  # Hysteresis: an eviction hides down to a low-water mark, so several turns pass before
  # the next one (hiding just enough would evict on every turn after the first).
  (def evictions (seq [i :range [1 (length bodies)] :when (> (stubs (bodies i)) (stubs (bodies (- i 1))))] i))
  (assert (<= 2 (length evictions) 5) (string/format "evictions at requests %q" evictions))
  (for k 1 (length evictions)
    (assert (>= (- (evictions k) (evictions (- k 1))) 8)
            (string/format "evictions at requests %q come too close" evictions)))
  # Hiding sufficed: nothing was summarized (agent/context.janet compaction-due).
  (assert (nil? (ctx :compaction)))
  # The request after an eviction is well under the budget (the low-water mark).
  (each i evictions
    (assert (< (real i) (* 0.6 budget)) (string/format "after eviction at %d: %d" i (real i))))

  # Between evictions the prompt prefix is byte-stable: every request repeats the one
  # before it (system, tools and messages, the same bytes) and only appends.
  (for i 1 (length bodies)
    (def [prev cur] [(json-decode (bodies (- i 1))) (json-decode (bodies i))])
    (assert (deep= (prev :tools) (cur :tools)))
    # The body is {"messages":[...],"model":...}: the earlier messages, as sent, must begin
    # the later body byte for byte.
    (def sent (bodies (- i 1)))
    (def stable (string/has-prefix? (string/slice sent 0 (string/find `],"model":` sent)) (bodies i)))
    (assert (= stable (not (index-of i evictions)))
            (string "request " i (if stable " is stable across an eviction" " changed its prefix without one"))))
  (each body bodies
    (def system (find |(= "system" ($ :role)) (messages-of body)))
    (assert (deep= system (find |(= "system" ($ :role)) (messages-of (first bodies))))))

  # Exact recall: a hidden result's stub names its entry, and recall returns it exactly,
  # also from the log reopened (which replays the hides and the estimate's anchor).
  (def hidden (sort (keys (ctx :hidden))))
  (assert (not (empty? hidden)))
  (def stub (find |(and (string? ($ :content)) (string/has-prefix? "[result hidden;" ($ :content)))
                  (messages-of (last bodies))))
  (assert (= (string "[result hidden; recall history entry " (first hidden) "]") (stub :content)))
  (def tools @{})
  (define-tool tools (recall-tool ctx))
  (def recalled (run-tool tools {:id "r" :name "recall" :arguments {:entry (first hidden)}}))
  (assert (= (json-encode ((recall-entry ctx (first hidden)) :message)) (get-in recalled [:content 0 :text])))
  (assert (string/find "turn 0 of the budget test." (get-in recalled [:content 0 :text])))
  (def again (open-context log))
  (assert (deep= (ctx :hidden) (again :hidden)))
  (assert (= (json-encode (visible-messages ctx)) (json-encode (visible-messages again))))
  (assert (= (estimate-context ctx) (estimate-context again))))
(print "Context budget fixtures passed")
