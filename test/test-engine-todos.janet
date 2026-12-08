# Ported from pa-core interaction/todo (the list) and session_engine/todo_reminder/tests.rs.
(use ./harness)
(import ../src/engine/todos :as todos)
(import ../src/agent :as agent)
(import ../src/types :as types)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-todos-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn list-of [& statuses]
  (map (fn [[i s]] (table/to-struct @{:id (string (inc i)) :text (string "step " (inc i)) :status s
                                      :phase (when (pos? i) "Fix")}))
       (pairs statuses)))

(deftest a-set-assigns-ids-statuses-and-phases
  (is= @[{:id "1" :text "read" :status "pending"}
         {:id "x" :text "fix it" :status "in_progress" :phase "Fix"}
         {:id "2" :text "run the suite" :status "pending" :phase "Fix" :note "all of it"}]
       (todos/parse-list ["read" {:phase "Fix" :items [{:id "x" :text "fix it" :status "in_progress"}
                                                     {:text " run the suite " :status :in_progress :note "all of it"}]}]))
  (throws (todos/parse-list [{:id "a" :text "x"} {:id "a" :text "y"}]) "duplicate todo id")
  (throws (todos/parse-list [{:text "x" :status "later"}]) "todo status must be one of")
  (throws (todos/parse-list [""]) "todo text must not be empty"))

(deftest a-merge-applies-every-change-or-none
  (def l (todos/parse-list ["a" "b" {:text "c" :status "in_progress"}]))
  (is= @["pending" "in_progress" "pending"]
       (map |($ :status) (todos/patch l [{:task "b" :status "in_progress"}])))
  (is= @[{:id "1" :text "a" :status "done" :note "ok"} {:id "2" :text "B" :status "pending"}
         {:id "3" :text "c" :status "in_progress"}]
       (todos/patch l [{:id "1" :status "done" :note "ok"} {:id "2" :text "B"}]))
  (throws (todos/patch l [{:id "1" :status "done"} {:id "9" :status "done"}])
          `no todo with id "9"; open tasks: 1 "a", 2 "b", 3 "c"; nothing was changed`)
  (throws (todos/patch @[] [{:task "x"}]) "the list is empty (set one first)"))

(defn told [cells &opt eager]
  (def r (todos/make-reminder :watched true :eager eager))
  (todos/run-started r @[])
  (def out @[])
  (eachp [i l] cells
    (when-let [t (todos/cell-finished r l)]
      (array/push out [(inc i) (if (= t todos/no-list-text) :no-list :stale)])))
  out)

(deftest a-run-without-a-list-is-told-once-at-its-fourth-cell
  (is= @[[4 :no-list]] (told (array/new-filled 10 @[]))))

(deftest an-eager-run-without-a-list-is-told-after-its-first-cell
  (is= @[[1 :no-list]] (told (array/new-filled 3 @[]) "always")))

(deftest an-open-list-unchanged-for-six-cells-is-told-once-per-stale-stretch
  (def set (list-of "in_progress" "pending"))
  (def advanced (list-of "done" "in_progress"))
  (is= @[[7 :stale] [17 :stale]] (told [;(array/new-filled 10 set) ;(array/new-filled 8 advanced)])))

(deftest a-turn-ending-with-open-items-is-reminded-up-to-the-maximum
  (def l (list-of "done" "in_progress" "pending"))
  (def r (todos/make-reminder :watched true))
  (todos/run-started r l)
  (def out @[])
  (repeat 4
    (array/push out (todos/turn-ended r l "Fixed the parser."))
    (todos/cell-finished r l))
  (is= "[todo-reminder]\n\nYou stopped with 2 open todo items:\nFix\n  - 2 step 2\n  - 3 step 3\n\nContinue with them, or mark each done (or dropped, when it is no longer needed) with :merge. If you need the user, ask them. (Reminder 1/3)"
       (out 0))
  (is= @[true true true false] (map truthy? out)))

(deftest a-turn-end-is-left-alone-when-the-run-should-stop
  (def l (list-of "in_progress"))
  (defn fresh [] (todos/run-started (todos/make-reminder :watched true) l))
  (def waiting (fresh))
  (is (todos/turn-ended waiting l "Done."))
  (is= [nil nil nil nil]
       [(todos/turn-ended waiting l "Done.")
        (todos/turn-ended (fresh) l "Should I also update the docs?")
        (todos/turn-ended (fresh) l "Fixed it." :budget-spent true)
        (todos/turn-ended (todos/run-started (todos/make-reminder :turn-end-max 0) l) l "Done.")])
  (is (string/find "If something blocks them, say what in your reply."
                   (todos/turn-ended (todos/run-started (todos/make-reminder) l) l "Done."))))

(deftest a-reply-that-asks-the-user-is-told-apart-from-a-report
  (def cases [["Fixed the parser and ran the suite." false]
              ["Which store should I use?" true]
              ["I fixed it. Want me to push it as well?" true]
              ["Please confirm the migration before I run it." true]
              ["The two options are above. Let me know which you prefer." true]
              ["Which should I use?\n\nI'd recommend Postgres." true]
              ["What changed: the lexer.\n\nAll tests pass." false]
              ["- **Next:** pick a name?" true]
              ["Picked up the fix from main." false]])
  (is= cases (tuple/slice (map (fn [[t _]] [t (todos/asks-the-user? t)]) cases))))

(deftest a-session-is-reminded-at-its-turn-end-and-goes-on
  (def events @[])
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp)
            :on-event |(when (= ($ :type) :todo-update) (array/push events ($ :items)))
            :script @[{:code `(todo :set ["parse" "test"])`}
                      {:text "Parsed."}
                      {:code `(todo :merge [{:id "1" :status "done"} {:id "2" :status "dropped"}])`}
                      {:text "All done."}]}))
  (defer (agent/close-session s)
    (is= {:text "All done." :steps 4 :stop :answered} (agent/run-turn s "go"))
    (def reminders (filter |(= ($ :custom) "todo_reminder") (s :messages)))
    (is= 1 (length reminders))
    (is (string/find "You stopped with 2 open todo items" ((first reminders) :text)))
    (is= 2 (length events))
    (is= @[] (todos/open-items (s :todos)))))

(report)
