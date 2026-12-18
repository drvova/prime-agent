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

# Budget: oldest tool results are hidden first, the step in progress never is,
# and the recall tool returns the exact hidden message.
(def ctx (new-context))
(record-entry ctx (user "start"))
(each id ["a" "b" "c"]
  (record-entry ctx {:role :assistant :content [(call id)]})
  (record-entry ctx (result id (string/repeat "x" 400))))
(def before (estimate-tokens (visible-messages ctx)))
(assert (empty? (fit-context ctx (* 2 before))))
(def hidden (fit-context ctx (- before 50)))
(assert (deep= @[2] hidden) "only as much as needed, oldest first")
(def all-hidden (fit-context ctx 1))
(assert (deep= @[4] all-hidden) "the result of the latest step stays visible")
(assert (= 7 (length (visible-messages ctx))) "hidden results become stubs, calls stay paired")
(def tools @{})
(define-tool tools (recall-tool ctx))
(def recalled (run-tool tools {:id "r" :name "recall" :arguments {:entry 2}}))
(assert (same? (result "a" (string/repeat "x" 400)) (json-decode (get-in recalled [:content 0 :text]))))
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
