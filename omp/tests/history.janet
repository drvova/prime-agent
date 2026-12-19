# Durable history (every change recorded through the context's OMP session backend and
# replayed on reopening) and the context budget policy.
(def base (string (or (os/getenv "TMPDIR") "/tmp") "/omp-history-" (os/time) "-"
                  (math/floor (* 1e9 (math/random)))))
(defn user [text] {:role :user :content [{:type :text :text text}]})
(defn call [id] {:type :tool-call :id id :name "eval" :arguments {:code "1"}})
(defn result [id text] {:role :tool-result :id id :name "eval" :content [{:type :text :text text}]})
(defn same? [a b] (= (json-encode a) (json-encode b)))
(defn remove-tree [p]
  (when (= :directory (os/stat p :mode)) (each n (os/dir p) (remove-tree (string p "/" n))) (os/rmdir p))
  (when (os/stat p) (os/rm p)))

(os/mkdir base)
(defer (remove-tree base)
  (def dirs (merge (data-dirs :env {"HOME" base} :cwd base) {:session-dir-override (string base "/sessions")}))
  # Every change is durable and replays to the same context.
  (def ctx (open-session-context nil :dirs dirs))
  (record-entry ctx (user "exact bytes: \"quoted\"\nnewline \x00 nul"))
  (record-entry ctx {:role :assistant :content [(call "c1")]} {:stop :tool-use :usage (usage :input 3)})
  (record-entry ctx (result "c1" "big result"))
  (evict-entry ctx 2)
  (record-entry ctx (user "second"))
  (evict-entry ctx 3)
  (restore-entry ctx 3)
  (def path (session-path-of ctx))
  (def again (open-session-context path :dirs dirs))
  (assert (same? (map |($ :message) (ctx :history)) (map |($ :message) (again :history))))
  (assert (same? (visible-messages ctx) (visible-messages again)))
  (assert (= "exact bytes: \"quoted\"\nnewline \x00 nul" (get-in (recall-entry again 0) [:message :content 0 :text])))
  (assert (= 3 (get-in (recall-entry again 1) [:meta :usage :input])))

  # A reopened context keeps appending to the same file.
  (record-entry again (user "third"))
  (assert (= 5 (length ((open-session-context path :dirs dirs) :history))))
  (assert (sync-context again))

  # Invalid messages are refused before anything is written.
  (def size (os/stat path :size))
  (assert (fails? |(record-entry again {:role :user :content "not blocks"})))
  (assert (fails? |(record-entry again {:role :user :content [{:type :text :text "x" :f print}]})))
  (assert (= size (os/stat path :size))))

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
(print "Durable history and context budget fixtures passed")
