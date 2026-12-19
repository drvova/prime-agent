# The session todo list: a hosted operation kept in the context and its durable log.
(def log (string (or (os/getenv "TMPDIR") "/tmp") "/prime-todo-" (os/time) "-"
                 (math/floor (* 1e9 (math/random))) ".jdn"))

(defer (when (os/stat log) (os/rm log))
  (def ctx (open-context log))
  (def s (open-eval-session :timeout 10 :handlers {"todo" (todo-handler ctx)}))
  (defn value [code]
    (def reply (eval-cell s code))
    (assert (reply :ok) (string code " => " (reply :error)))
    (reply :value))
  (defn data [code] (parse (value code)))
  (defn refusal [code]
    (def reply (eval-cell s code))
    (assert (not (reply :ok)) (string code " should fail"))
    (reply :error))

  (assert (deep= @{:items @[]} (data `(todo)`)) "no list yet")
  # A set: strings, items and phases; ids fill the free numbers; one item in progress.
  (assert (deep= @[@{:id "1" :text "read" :status "done"}
                   @{:id "a" :text "plan" :status "in_progress" :note "first"}
                   @{:id "2" :text "edit" :status "pending" :phase "build"}
                   @{:id "3" :text "test" :status "pending" :phase "build"}]
                 (data `((todo [{:text " read " :status "done"}
                                {:id "a" :text "plan" :status :in_progress :note "first"}
                                {:phase "build" :items ["edit" {:text "test" :status "in_progress"}]}])
                         :items)`)))
  # Merge: by id or exact text; starting one item sets the active one back; "" clears a note.
  (assert (deep= @["pending" "in_progress" nil]
                 (data `(def l ((todo [{:id "a" :note ""} {:task "edit" :status "in_progress"}] :merge true) :items))
                        @[((l 1) :status) ((l 2) :status) ((l 1) :note)]`)))
  # A bad change leaves the whole batch undone and quotes the open tasks.
  (def missing (refusal `(todo [{:id "1" :status "dropped"} {:id "zz" :status "done"}] :merge true)`))
  (assert (string/find `no todo with id "zz"; open tasks: a "plan", 2 "edit", 3 "test"; nothing was changed` missing) missing)
  (assert (= "done" (value `((((todo) :items) 0) :status)`)))
  (assert (string/find "must be one of" (refusal `(todo [{:text "x" :status "later"}])`)))
  (assert (string/find "duplicate todo id" (refusal `(todo [{:id "x" :text "a"} {:id "x" :text "b"}])`)))
  (assert (string/find "at most 100" (refusal `(todo (seq [i :range [0 101]] (string i)))`)))
  (assert (string/find "longer than 500" (refusal `(todo [(string/repeat "x" 501)])`)))
  (assert (= "1000" (value `(length ((((todo [(string/repeat "\u00e9" 500)]) :items) 0) :text))`))
          "500 characters (1000 bytes) fit")
  (assert (string/find "more than one todo" (refusal `(todo ["same" "same"]) (todo {:task "same" :status "done"} :merge true)`)))
  (assert (string/find "not :phase" (refusal `(todo {:id "1" :phase "x"} :merge true)`)))
  (assert (string/find "needs at least one" (refusal `(todo [] :merge true)`)))
  (value `(todo [{:id "k" :text "kept" :status "in_progress"}])`)
  # Unchanged lists are not rewritten, so repeating a call cannot grow the log.
  (def size (length (slurp log)))
  (value `(todo [{:id "k" :text "kept" :status "in_progress"}])`)
  (assert (= size (length (slurp log))) "an unchanged list is not appended again")
  (close-eval-session s)
  # The encoded list is capped (non-ASCII text grows when written).
  (assert (fails? |(set-todos (new-context) {:items (seq [i :range [0 100]]
                                                       {:id (string i) :text (string/repeat "\xC3\xA9" 249)})}))
          "an oversized todo list is refused")

  # The list survives a reload of the session's log.
  (def reloaded (open-context log))
  (assert (deep= (ctx :todos) (reloaded :todos)))
  (assert (= "kept" (get-in reloaded [:todos :items 0 :text])))
  (assert (deep= {:items []} ((new-context) :todos)) "a fresh context has an empty list")
  (print "Todo fixtures passed"))
