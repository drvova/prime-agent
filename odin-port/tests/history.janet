# Durable history (append-only log, replay) and the context budget policy.
(def log (string (or (os/getenv "TMPDIR") "/tmp") "/prime-history-" (os/time) "-"
                 (math/floor (* 1e9 (math/random))) ".jdn"))
(defn user [text] {:role :user :content [{:type :text :text text}]})
(defn call [id] {:type :tool-call :id id :name "eval" :arguments {:code "1"}})
(defn result [id text] {:role :tool-result :id id :name "eval" :content [{:type :text :text text}]})
(defn same? [a b] (= (json-encode a) (json-encode b)))

(defer (when (os/stat log) (os/rm log))
  # Every change is durable and replays to the same context.
  (def ctx (open-context log))
  (record-entry ctx (user "exact bytes: \"quoted\"\nnewline \x00 nul"))
  (record-entry ctx {:role :assistant :content [(call "c1")]} {:stop :tool-use :usage (usage :input 3)})
  (record-entry ctx (result "c1" "big result"))
  (evict-entry ctx 2)
  (record-entry ctx (user "second"))
  (evict-entry ctx 3)
  (restore-entry ctx 3)
  (def again (open-context log))
  (assert (same? (ctx :history) (again :history)))
  (assert (same? (visible-messages ctx) (visible-messages again)))
  (assert (= "exact bytes: \"quoted\"\nnewline \x00 nul" (get-in (recall-entry again 0) [:message :content 0 :text])))
  (assert (= 3 (get-in (recall-entry again 1) [:meta :usage :input])))

  # A reopened context keeps appending to the same log.
  (record-entry again (user "third"))
  (assert (= 5 (length ((open-context log) :history))))
  # A record is in the file as soon as it is recorded (its fsync completes in the
  # background, before the next append); sync-context waits for it.
  (assert (sync-context again))
  (assert (sync-context again) "nothing pending")

  # Invalid messages are refused before anything is written.
  (def size (os/stat log :size))
  (assert (fails? |(record-entry again {:role :user :content "not blocks"})))
  (assert (fails? |(record-entry again {:role :user :content [{:type :text :text "x" :f print}]})))
  (assert (= size (os/stat log :size)))

  # A torn final append (crash mid-write) is ignored; corruption elsewhere refuses the log.
  (spit log "[:entry 5 {:role :user :con" :ab)
  (assert (= 5 (length ((open-context log) :history))))
  (spit log (string (slurp log) "\n"))
  (assert (fails? |(open-context log)))
  (os/rm log)
  (spit log "[:entry 1 {:role :user :content [{:type :text :text \"skipped id\"}]}]\n")
  (assert (fails? |(open-context log)))
  (spit log "[:hide 0]\n")
  (assert (fails? |(open-context log)))
  (spit log "(os/exit 3)\n")
  (assert (fails? |(open-context log)))
  (os/rm log))

# The estimate (Rust's estimate_tokens and estimate_context_tokens): chars/4 a message, and
# once a reply reported usage, that usage plus chars/4 of what came after it.
(let [ctx (new-context)]
  (record-entry ctx (user "12345678"))
  (assert (= 2 (estimate-context ctx)) "8 chars, 2 tokens")
  (assert (= 7 (estimate-context ctx 5)) "with no usage yet, the system prompt and tools count too")
  (record-entry ctx {:role :assistant :content [(call "u")] :stop :tool-use}
                {:usage (usage :input 900 :cache-read 40 :cache-write 10 :output 50)})
  (record-entry ctx (result "u" "12345678"))
  (assert (= 1002 (estimate-context ctx 5)) "the reported 1,000 (output included) and 2 after it")
  # A failed reply, or one that reported nothing, anchors nothing.
  (record-entry ctx {:role :assistant :content [{:type :text :text "half"}] :stop :error} {:usage (usage :input 5000)})
  (record-entry ctx {:role :assistant :content [{:type :text :text "none"}] :stop :stop} {:usage (usage)})
  (assert (= 1004 (estimate-context ctx)))
  # A hide makes the usage stale (it measured another projection): no estimate, so no
  # eviction, until the next reply reports again.
  (evict-entry ctx 2)
  (assert (nil? (estimate-context ctx)))
  (assert (empty? (fit-context ctx 1)))
  (record-entry ctx {:role :assistant :content [{:type :text :text "ok"}] :stop :stop} {:usage (usage :input 300 :output 1)})
  (assert (= 301 (estimate-context ctx))))

# Eviction: crossing the budget hides, at once, the oldest tool results until the context is
# down to half the budget, never one within the newest keep-recent (budget / 8) tokens nor
# the step in progress's; nothing below the budget.
(defn steps [ctx]
  (record-entry ctx (user "start"))
  (each id ["a" "b" "c" "d" "e" "f" "g" "h" "i" "j"]
    (record-entry ctx {:role :assistant :content [(call id)] :stop :tool-use})
    (record-entry ctx (result id (string/repeat "x" 4000)))))
(def ctx (new-context))
(steps ctx)
(def before (estimate-context ctx))
(assert (= 10042 before) "1,004 a step, 2 for the prompt")
(assert (empty? (fit-context ctx before)) "not over the budget")
(def hidden (fit-context ctx (- before 42)))
(assert (deep= @[2 4 6 8 10 12] hidden) "the oldest first, each saving 990, until at most 5,000 are left")
(assert (< 4000 (estimate-context ctx) 5000) "the low-water mark: just under half the budget")
(assert (empty? (fit-context ctx 10000)) "under the budget again: nothing more goes")
(let [ctx (new-context)]
  (steps ctx)
  # Half of 1,000 is out of reach: everything before the newest 125 tokens goes (the cut
  # moved past a result to its step's end), and the latest step's result stays.
  (assert (deep= @[2 4 6 8 10 12 14 16 18] (fit-context ctx 1000)))
  (assert (= 21 (length (visible-messages ctx))) "hidden results become stubs, calls stay paired"))
(def tools @{})
(define-tool tools (recall-tool ctx))
(def recalled (run-tool tools {:id "r" :name "recall" :arguments {:entry 2}}))
(assert (same? (result "a" (string/repeat "x" 4000)) (json-decode (get-in recalled [:content 0 :text]))))
(assert ((run-tool tools {:id "r" :name "recall" :arguments {:entry 99}}) :error))

# The agent applies the budget before each request.
(var seen nil)
(defn scripted [request on-event]
  (set seen request)
  {:role :assistant :content [{:type :text :text "ok"}] :stop :stop :usage (usage)})
(def budgeted (new-context))
(record-entry budgeted (user "start"))
(record-entry budgeted {:role :assistant :content [(call "a")]})
(record-entry budgeted (result "a" (string/repeat "y" 4000)))
(record-entry budgeted {:role :assistant :content [{:type :text :text "done"}]})
(agent-turn @{:context budgeted :call scripted :model "m" :tools @{} :budget 1 :context-budget 200} "next")
(assert (string/find "recall history entry 2" (get-in seen [:messages 2 :content 0 :text])))
# Fifth review: a failed append (or fsync) is sticky for its log: nothing more is appended
# after a record that may be torn or lost, and native/sync keeps failing.
(when (os/stat "/dev/full")
  (assert (fails? |(native/append "/dev/full" "x\n")))
  (assert (fails? |(native/sync "/dev/full")) "a failed append fails the log's sync")
  (assert (fails? |(native/append "/dev/full" "y\n")) "and every later append"))

(print "Durable history and context budget fixtures passed")
