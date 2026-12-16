(def ctx (new-context))
(def first-id (record-entry ctx :user "retain exact text"))
(evict-entry ctx first-id)
(assert (= 0 (length (visible-history ctx))))
(assert (= "retain exact text" ((recall-entry ctx first-id) 2)))
(restore-entry ctx first-id)
(assert (= 1 (length (visible-history ctx))))

# Scripted provider exercises the real agent control flow without network keys.
(def replies @[
  {:kind :eval :text "(def learned 41)"}
  {:kind :eval :text "(+ learned 1)"}
  {:kind :final :text "done"}])
(var cursor 0)
(defn provider [history]
  (when (= cursor 2)
    (def actual ((last history) 2))
    (assert (= ":ok 42" actual) (string "unexpected evaluation result: " actual)))
  (def reply (replies cursor))
  (++ cursor)
  reply)

(def env (table/clone (curenv)))
(defn trusted-eval [source] (eval-string source env))
(def result (agent-turn ctx provider trusted-eval "learn a value" 4))
(assert (= :complete (result :status)))
(assert (= "done" (result :text)))

(def error-context (new-context))
(defn always-eval [history] {:kind :eval :text "(error :expected)"})
(def stopped (agent-turn error-context always-eval trusted-eval "test budget" 2))
(assert (= :budget (stopped :status)))
(assert (= 5 (length (error-context :history))))
(assert (= ":error expected" ((last (visible-history error-context)) 2)))
(print "Agent loop and exact recall tests passed")
