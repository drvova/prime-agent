# Questions through the daemon (agent/daemon.janet; store.odin questions_to_host for native
# confirmations, the hosted `ask` for the cell's questions, agent/question.janet): a cell's
# confirmation (checkpoint restore) or `ask` reaches the client whose turn runs and only
# that connection's answer settles it; decline, timeout, wrong ids, other connections,
# disconnects and cancels; cells cannot answer; `tui --socket` attached to `serve`.
(def port (or (os/getenv "OMP_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def data (string (or (os/getenv "TMPDIR") "/tmp") "/prime-questions-" (os/time) "-"
                  (math/floor (* 1e9 (math/random)))))
(def work (string data "/work"))
(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/stat p) (os/rm p)))
# The test-only unattended "yes" is set on purpose: in `serve` it must never answer.
(def child-env {"OMP_ROOT" (os/cwd) "OMP_DATA" data "OMP_TEST_KEY" "test-secret"
                "OMP_CREDENTIAL_BINDINGS" (string "OMP_TEST_KEY=" origin)
                "OMP_APPROVE_WITHOUT_TTY" "yes" "HOME" data "COLUMNS" "100" "LINES" "30"
                "PATH" (os/getenv "PATH")})

(defn read-until [proc out marker &opt seconds]
  (def done (ev/chan))
  (ev/go (fn []
           (try (ev/with-deadline (or seconds 30)
                  (while (and (not (string/find marker out)) (:read (proc :out) 4096 out))))
             ([_] nil))
           (ev/give done true)))
  (ev/take done)
  (string/find marker out))

# Like read-until, until the TUI's status bar is idle again after marker: the turn has
# ended, so a Ctrl-C now exits instead of cancelling (keys are read as they arrive).
(defn read-until-idle [proc out marker]
  (defn idle? [] (when-let [at (string/find marker out)] (string/find "│ idle │" out at)))
  (def done (ev/chan))
  (ev/go (fn []
           (try (ev/with-deadline 30 (while (and (not (idle?)) (:read (proc :out) 4096 out))))
             ([_] nil))
           (ev/give done true)))
  (ev/take done)
  (idle?))

(defn start-daemon [socket & args]
  (def daemon (os/spawn [(os/getenv "OMP_BIN") "serve" "--socket" socket ;args] :pe (merge child-env {:err :pipe})))
  (var up false)
  (for attempt 0 400 (unless up (set up (truthy? (os/stat socket))) (unless up (os/sleep 0.025))))
  (assert up "daemon did not start")
  daemon)

(def server (os/spawn [(os/getenv "OMP_BIN") "agent/json.janet" "tests/http-server.janet"] :p))
(defer (do (os/proc-kill server) (os/proc-wait server) (remove-tree data))
  (var ready false)
  (for attempt 0 200
    (unless ready
      (set ready (= 200 ((http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)))
      (unless ready (os/sleep 0.025))))
  (assert ready "fixture server did not start")
  (os/mkdir data)
  (os/mkdir work)
  # A session nobody answers (no :ask): ask has nobody.
  (def plain (open-eval-session :timeout 5))
  (def asked (eval-in-session plain `(let [r (ask "Which store?" :choices ["sqlite" "pg"] :default "sqlite")] (string (r :status) "/" (r :answer)))`))
  (assert (= "no_user/sqlite" (asked :value)) (string/format "%q" asked))
  (assert (string/find "a choice question needs at least two choices" ((eval-in-session plain `(ask "q" :choices ["one"])`) :error)))
  # Cells cannot reach host natives, nor smuggle an answer into a request.
  (assert (not ((eval-in-session plain `(native/session-answer 1 true "yes")`) :ok)))
  (assert (string/find "unknown capability" ((eval-in-session plain `(cap/call "checkpoint-restore" "0123456789ab" "yes")`) :error)))
  # The full ask (Rust's `ask` with `question`/`choice`): nobody to ask gives every
  # question's recommended answer; questions are checked in the host wherever they are asked.
  (def form-no-user (eval-in-session plain `(let [r (ask [(question :db "Which store?" :choices ["sqlite" (choice "pg" "Postgres" :description "a server")] :recommended "pg")
                                                   (question :ok "Proceed?" :kind :yes-no :recommended false)
                                                   (question :langs "Languages?" :kind :multi :choices ["janet" "odin"] :recommended ["odin"])
                                                   (question :cards "Keep?" :kind :deck :cards ["a" "b"] :recommended [true :skip])
                                                   (question :name "Name?")])]
                                         (string/format "%s %s %j %j %j %j" (r :status) (get-in r [:answers :db]) (get-in r [:answers :ok])
                                                        (get-in r [:answers :langs]) (get-in r [:answers :cards]) (get-in r [:answers :name])))`))
  (assert (= `no_user pg false @["odin"] @[true :skip] nil` (form-no-user :value)) (string/format "%q" form-no-user))
  (assert (= "no_user/@[\"a\" \"b\"]" ((eval-in-session plain `(let [r (ask "Which?" :choices ["a" "b" "c"] :multi true :default ["a" "b"])] (string/format "%s/%j" (r :status) (r :answer)))`) :value)))
  (each [code message] [[`(ask [(question :a "x") (question :a "y")])` "keys must be distinct"]
                        [`(ask [(question :a "x" :kind :deck)])` "a deck holds 1 to 50 cards"]
                        [`(ask [(question :a "x" :kind :deck :cards ["a" "b"] :recommended [true])])` "ask default does not fit the question"]
                        [`(ask "x" :choices ["a" "a"])` "ask choices must be distinct"]
                        [`(ask [{:key "a" :text "x" :kind :text} {:text "y" :kind :text :key "b"}] :choices ["a" "b"])` "takes no :choices"]
                        [`(cap/call "ask" (json-encode {:items [{:text "x" :kind "text"} {:text "y" :kind "text"}]}))` "each question of a form has a key"]
                        [`(cap/call "ask" (json-encode {:items (seq [i :range [0 21]] {:key (string i) :text "x" :kind "text"})}))` "at most 20 questions"]
                        [`(cap/call "ask" "{not json")` "malformed question"]
                        [`(cap/call "ask" "[1]")` "malformed question"]
                        [`(cap/call "ask" "{}" "{}")` "malformed question"]
                        [`(cap/call "ask" (json-encode {:items []}))` "ask requires at least one question"]
                        [`(cap/call "ask" (json-encode {:items [{:text "x" :kind "text"}] :timeout 0}))` "ask timeout must be 1 to 86400 seconds"]]
    (def r (eval-in-session plain code))
    (assert (and (not (r :ok)) (string/find message (r :error))) (string/format "%s: %q" code r)))
  # The line syntax every client shares (agent/question.janet, host and clients): numbers,
  # values, labels, typed answers, notes after '#', yes/no and decks.
  (def q {:items [{:key "db" :text "Which?" :kind "single" :choices [{:value "sqlite"} {:value "pg" :label "Postgres"}]}
                  {:key "l" :text "Langs?" :kind "multi" :choices [{:value "janet"} {:value "odin"}]}
                  {:key "ok" :text "Go?" :kind "yes_no"}
                  {:key "c" :text "Keep?" :kind "deck" :cards ["a" "b" "c"]}]})
  (assert (deep= @{:answer @["pg"] :note "it scales"} (question-line q 0 "2 # it scales")))
  (assert (deep= @{:answer @["pg"]} (question-line q 0 "postgres")))
  (assert (deep= @{:answer @["pg"]} (question-line q 0 "+2")))
  (assert (deep= @{:answer @["mysql"]} (question-line q 0 "mysql")) "a typed answer of the user's own")
  (assert ((question-line q 0 "mysql # why") :error) "a note goes with a choice")
  (assert (deep= @{:answer @["janet" "odin" "zig"]} (question-line q 1 "1, odin, zig")))
  (assert (deep= @{:answer @["janet"]} (question-line q 1 "1, janet")) "a value once")
  (assert ((question-line q 1 "zig, c") :error) "at most one typed answer")
  (assert (deep= @{:answer @["no"]} (question-line q 2 "N")))
  (assert ((question-line q 2 "maybe") :error))
  (assert (deep= @{:answer @["yes" "skip" "no"]} (question-line q 3 "y s n")))
  (assert (deep= @{:answer @["yes" "skip" "no"]} (question-line q 3 "Y,s,\u00a0n")))
  (assert ((question-line q 3 "y n") :error) "one per card")
  (assert (= "no such question" ((question-line q 9 "y") :error)))
  (assert (= "an answer is a string" ((question-line q 0 nil) :error)))
  (assert (= "a choice question needs at least two choices" ((question-line {:items [{:text "x" :kind "single" :choices ["a"]}]} 0 "a") :error)))
  (assert (nil? (question-check-reply (question-parse q) {:answer "pg" :more [["janet"] "yes" ["no" "no" "skip"]] :notes [{:item 0 :choice "pg" :note "n"}]})))
  (each [reply why] [[{:answer "pg" :more [["janet"] "yes"]} "a deck answer"]
                     [{:answer "pg" :more [["janet"] "maybe" ["no" "no" "no"]]} "yes/no"]
                     [{:answer "pg" :more [["janet"] "yes" ["no" "no" "no"] "extra"]} "more questions than the form asks"]
                     [{:answer "pg" :more [["janet"] "yes" ["no" "no" "no"]] :notes [{:item 0 :choice "mysql" :note "n"}]} "not one of the choices"]
                     [{:answer "pg" :more [["janet"] "yes" ["no" "no" "no"]] :notes [{:item 0 :choice "pg" :note " "}]} "a note is 1 to"]
                     [{:answer "pg" :more [["janet"] "yes" ["no" "no" "no"]] :notes [{:item 7 :choice "pg" :note "n"}]} "a note names question 7 the form does not ask"]
                     [{:answer "pg" :more [["janet"] "yes" ["no" "no" "no"]] :notes [{:item 0.5 :choice "pg" :note "n"}]} "a note is {item, choice, note}"]
                     [{:answer "pg" :more [["janet"] "yes" ["no" "no" "no"]] :notes {}} "notes is a list"]
                     [{:answer "pg" :more "x"} "more is a list of answers"]
                     [{:answer [1]} "an answer is a string"]
                     [{:answer 3} "an answer is a string"]]
    (def got (question-check-reply (question-parse q) reply))
    (assert (and got (string/find why got)) (string/format "%q: %q" reply got)))

  # The schema: every malformed question is refused with why, wherever it is asked.
  (defn refusal [question] (try (do (question-parse question) nil) ([why] why)))
  (defn item [& fields] {:items [(struct :text "x" :kind "text" ;fields)]})
  (each [question why]
        [[nil "malformed question"]
         [{:items "x"} "ask requires at least one question"]
         [(item :kind "essay") "question kind must be text, single, multi, yes_no, or deck"]
         [(item :kind 1) "question kind must be text, single, multi, yes_no, or deck"]
         [{:items ["x"]} "each question is an object"]
         [(item :text "  ") "ask requires a non-empty question"]
         [(item :text 7) "ask requires a non-empty question"]
         [(item :text (string/repeat "é" 2001)) "a question is at most 2000 characters"]
         [(item :key (string/repeat "k" 201)) "a question key is at most 200 characters"]
         [(item :key false) "ask requires a non-empty question key"]
         [(item :choices "a") "ask choices must be a list"]
         [(item :choices ["a" "b"]) "only a choice question has choices"]
         [(item :kind "single" :choices (seq [i :range [0 21]] (string i))) "a question offers at most 20 choices"]
         [(item :kind "single" :choices ["a" ""]) "an ask choice is a non-empty string or a choice with a value"]
         [(item :kind "single" :choices ["a" 2]) "an ask choice is a non-empty string or a choice with a value"]
         [(item :kind "single" :choices ["a" {:label "B"}]) "ask requires a non-empty choice value"]
         [(item :kind "single" :choices ["a" {:value "b" :label false}]) "ask requires a non-empty choice label"]
         [(item :kind "multi" :choices ["a" {:value " a "}]) "ask choices must be distinct"]
         [(item :kind "single" :choices ["a" "b"] :cards ["c"]) "only a deck has cards"]
         [(item :kind "deck" :cards "c") "ask cards must be a list of strings"]
         [(item :kind "deck" :cards ["c" 1]) "ask cards must be strings"]
         [(item :kind "deck" :cards (seq [i :range [0 51]] "c")) "a deck holds 1 to 50 cards"]
         [(item :kind "deck" :cards ["c" " "]) "a deck card is 1 to 2000 characters"]
         [(item :kind "yes_no" :default ["maybe"]) `ask default does not fit the question: a yes/no answer is "yes" or "no"`]
         [(item :kind "single" :choices ["a" "b"] :default ["x" "y"]) "ask default does not fit the question: a single-choice answer"]
         [(item :default "x") "ask default must be a list of strings"]
         [{:items [{:key "a" :text "x" :kind "text"} {:key "a" :text "y" :kind "text"}]} `a form's question keys must be distinct; "a" repeats`]
         [(merge (item) {:context ""}) "ask requires a non-empty context"]
         [(merge (item) {:context (string/repeat "c" 20001)}) "a context is at most 20000 characters"]
         [(merge (item) {:timeout "10"}) "ask timeout is a number of seconds"]
         [(merge (item) {:timeout 86401}) "ask timeout must be 1 to 86400 seconds"]]
    (def got (refusal question))
    (assert (and got (string/has-prefix? why got)) (string/format "%q: %q" question got)))
  # What fits is normalized: trimmed texts, choices as {:value ...}, empty parts dropped.
  (assert (deep= {:items [{:key "db" :text "Which?" :kind "single" :choices [{:value " pg"} {:value "lite" :label "SQLite"}] :default ["lite"]}]
                  :context "why" :timeout 30}
                 (question-parse {:items [{:key " db " :text " Which? " :kind "single" :choices [" pg" {:value "lite " :label "SQLite" :description nil}]
                                           :cards [] :default ["lite"]}]
                                  :context " why " :timeout 30})))
  # Settlements: only an answer that fits the question the cell asked is the cell's.
  (def one (question-parse {:items [{:text "x" :kind "single" :choices ["a" "b"] :default ["b"]}]}))
  (assert (deep= {:status "answered" :answer ["a"] :more [] :notes []} (question-settle one {:status "answered" :answer "a"})))
  (assert (deep= {:status "declined" :answer [] :more [] :notes []} (question-settle one {:status "answered" :answer ["a" "b"]})))
  (assert (deep= {:status "declined" :answer [] :more [] :notes []} (question-settle one {:status "answered"})))
  (assert (deep= {:status "timed_out" :answer ["b"] :more [] :notes []} (question-settle one {:status "timed_out"})))
  (assert (deep= {:status "interrupted" :answer [] :more [] :notes []} (question-settle one {:status "interrupted"})))
  (assert (deep= {:status "refused" :error "refused"} (question-settle one {:status "refused" :error 3})))
  (assert (= "declined" ((question-settle one "answered") :status)))
  (close-eval-session plain)
  # Time the human takes to answer does not count against the cell's deadline (the hosted
  # ask is :human-hosted); another hosted operation's time does.
  (def slow (open-eval-session :timeout 1 :handlers {"slow" (fn [_ _] (ev/sleep 1.5) "done")}
                               :ask (fn [kind q] (ev/sleep 1.5) {:status "answered" :answer "pg"})))
  (def waited (eval-in-session slow `(let [r (ask "Which?")] (string (r :status) "/" (r :answer)))`))
  (assert (= "answered/pg" (waited :value)) (string/format "%q" waited))
  (assert (string/find "time limit" ((eval-in-session slow `(cap/call "slow")`) :error)))
  (close-eval-session slow)
  (write-models-yml data origin {"script" "/script" "gate" "/gate"})
  (def socket (string data "/d.sock"))
  (def daemon (start-daemon socket))
  (defer (do (os/proc-kill daemon) (os/proc-wait daemon))
    (defn turn [session text on-message]
      (def seen @[])
      (def done (daemon-request socket {:type "prompt" :session session :text text :cwd work
                                        :provider "script" :model "m" :access "write"
                                        :restore-checkpoints true}
                                |(do (array/push seen $) (on-message $))))
      [done seen])
    (defn types [seen] (map |($ :type) seen))
    (defn said [seen] (string/join (keep |(when (= "text" ($ :type)) ($ :delta)) seen)))
    (def restore-snippet `RUN:(def c (checkpoint "base\e[2J")) (fs-write "a.txt" "changed") (let [r (checkpoint :restore (c :id))] (string (r :status) " " (r :restored)))`)
    (spit (string work "/a.txt") "original")

    # Approved: the question names the change; only this connection's "yes" restores.
    (def [done seen] (turn "s" restore-snippet
                             |(when (= "question" ($ :type)) (($ :send) {:type "answer" :id ($ :id) :answer "yes"}))))
    (assert (= "complete" (done :status)) (string/format "%q" seen))
    (def question (find |(= "question" ($ :type)) seen))
    (assert (= "confirm" (question :kind)))
    (assert (string/find "a.txt" (question :text)) (question :text))
    (assert (string/find "saw: restored 1" (said seen)) (said seen))
    (assert (= "original" (string (slurp (string work "/a.txt")))) (string/format "%q" seen))
    (assert (deep= @["question" "answered" "question-closed"]
                   (filter |(index-of $ ["question" "answered" "question-closed"]) (types seen))))
    # Its text is escaped on a client's screen.
    (assert (not (string/find "\e[2J" (tui-sanitize (question :text)))))

    # Declined, and refused answers: a wrong id on the asking connection, and the right
    # id from another connection, change nothing.
    (def [done seen]
      (turn "s" restore-snippet
              (fn [m]
                (when (= "question" (m :type))
                  ((m :send) {:type "answer" :id "q00" :answer "yes"})
                  (def other (daemon-request socket {:type "answer" :id (m :id) :answer "yes"} (fn [_] nil)))
                  (assert (= "answer-refused" (other :type)) (string/format "%q" other))
                  ((m :send) {:type "answer" :id (m :id) :answer 1})
                  ((m :send) {:type "answer" :id (m :id) :answer "no"})))))
    (assert (string/find "saw: declined 0" (said seen)) (said seen))
    (assert (= "changed" (string (slurp (string work "/a.txt")))))
    (assert (= 2 (count |(= "answer-refused" $) (types seen))) (string/format "%q" (types seen)))

    # A client that goes away: nobody answers (no_user), not the unattended test switch,
    # and the turn its prompt started is cancelled (its cells with it); the session serves
    # the next prompt.
    (spit (string work "/a.txt") "original")
    (def conn (native/daemon-connect socket))
    (:write conn (string (json-encode {:type "prompt" :session "s" :text `RUN:(def c (checkpoint "x")) (fs-write "a.txt" "gone") (def r ((checkpoint :restore (c :id)) :status))`
                                       :cwd work :provider "script" :model "m"}) "\n"))
    (def buf @"")
    (while (and (not (string/find `"question"` buf)) (:read conn 4096 buf)))
    (:close conn)
    (def [done seen] (turn "s" "RUN:1" (fn [_] nil)))
    (assert (and (= "complete" (done :status)) (string/find "a new session started" (said seen))) (said seen))
    (assert (= "gone" (string (slurp (string work "/a.txt")))))

    # The cell's ask: choices reach the client; the answer is the cell's; a timeout gives
    # the default.
    (defn ask-snippet [& args] (string/format "RUN:(let [r (ask %s)] (string (r :status) \"/\" (r :answer)))" (string/join args " ")))
    (def [_ seen] (turn "s" (ask-snippet `"Which store?" :choices ["sqlite" "pg"] :default "sqlite"`)
                          |(when (= "question" ($ :type)) (($ :send) {:type "answer" :id ($ :id) :answer "pg"}))))
    (def q (find |(= "question" ($ :type)) seen))
    (assert (and (= "ask" (q :kind)) (= "Which store?" (q :text)) (deep= @["sqlite" "pg"] (q :choices))))
    (assert (string/find "saw: answered/pg" (said seen)) (said seen))
    # Review 4: a cell cannot shorten its question below the minimum timeout (5 s here),
    # nor ask more than MAX_EVAL_QUESTIONS (16) questions in one cell.
    (def [_ seen] (turn "s" `RUN:((json-decode (cap/call "ask" (json-encode {:items [{:text "Quick?" :kind "text"}] :timeout 0.001}))) :status)`
                        |(when (= "question" ($ :type)) (ev/sleep 1.2) (($ :send) {:type "answer" :id ($ :id) :answer "late"}))))
    (assert (string/find "saw: answered" (said seen)) (said seen))
    (def [_ seen] (turn "s" `RUN:(var n 0) (def r (try (do (repeat 20 (ask "Again?") (++ n)) "no limit") ([e] e))) (string n " " r)`
                        |(when (= "question" ($ :type)) (($ :send) {:type "answer" :id ($ :id) :answer "ok"}))))
    (assert (string/find "saw: 16 " (said seen)) (said seen))
    (assert (string/find "too many questions" (said seen)) (said seen))
    (def [_ seen] (turn "s" (ask-snippet `"Name?"`) |(when (= "question" ($ :type)) (($ :send) {:type "answer" :id ($ :id)}))))
    (assert (string/find "saw: declined/" (said seen)) (said seen))

    # A form over the protocol: every question reaches the client with its kind, choices,
    # cards and context; an answer that does not fit is refused natively and the question
    # stays open; the fitting one (with a note) is what the cell reads.
    (def form-snippet `RUN:(def r (ask [(question :db "Which store?" :choices ["sqlite" (choice "pg" "Postgres" :description "a server")] :recommended "sqlite")
                                     (question :langs "Languages?" :kind :multi :choices ["janet" "odin" "rust"])
                                     (question :go "Proceed?" :kind :yes-no)
                                     (question :cards "Keep these?" :kind :deck :cards ["a.txt" "b.txt"])
                                     (question :name "Name it")] :context "Setup *now*"))
                    (string/format "%s|%s|%j|%j|%j|%s|%s" (r :status) (string (get-in r [:answers :db])) (get-in r [:answers :langs])
                                   (get-in r [:answers :go]) (get-in r [:answers :cards]) (string (get-in r [:answers :name]))
                                   (string/join (map |(string ($ :question) "=" ($ :choice) ":" ($ :note)) (r :notes)) ";"))`)
    (def [_ seen] (turn "s" form-snippet
                        (fn [m]
                          (when (= "question" (m :type))
                            ((m :send) {:type "answer" :id (m :id) :answer "pg" :more [["janet"] "maybe" ["yes" "no"] "x"]})
                            ((m :send) {:type "answer" :id (m :id) :answer "pg" :more [["janet" "zig"] "yes" ["yes" "skip"] "prime"]
                                        :notes [{:item 0 :choice "pg" :note "it scales"}]})))))
    (def fq (find |(= "question" ($ :type)) seen))
    (assert (and (= "ask" (fq :kind)) (= 5 (length (fq :items))) (= "Setup *now*" (fq :context)) (nil? (fq :choices))) (string/format "%q" fq))
    (assert (deep= @["yes_no" @["a.txt" "b.txt"] "Postgres" @["sqlite"]]
                   @[(((fq :items) 2) :kind) (((fq :items) 3) :cards) (((((fq :items) 0) :choices) 1) :label) (((fq :items) 0) :default)]))
    (def refused (find |(= "answer-refused" ($ :type)) seen))
    (assert (and refused (string/find "yes/no" (refused :error))) (string/format "%q" seen))
    (assert (string/find `saw: answered|pg|@["janet" "zig"]|true|@[true :skip]|prime|db=pg:it scales` (said seen)) (said seen))
    # Declined (null) and a single multi-choice question answered with a list.
    (def [_ seen] (turn "s" form-snippet |(when (= "question" ($ :type)) (($ :send) {:type "answer" :id ($ :id) :answer nil}))))
    (assert (string/find "saw: declined||nil|nil|nil||" (said seen)) (said seen))
    (def [_ seen] (turn "s" `RUN:(let [r (ask "Which?" :choices ["a" "b" "c"] :multi true)] (string/format "%s/%j" (r :status) (r :answer)))`
                        |(when (= "question" ($ :type)) (($ :send) {:type "answer" :id ($ :id) :answer ["a" "c"]}))))
    (assert (string/find `saw: answered/@["a" "c"]` (said seen)) (said seen))

    # Cancel: only the named session's running turn; the open question settles cancelled.
    (def [done seen]
      (turn "s" restore-snippet
              (fn [m]
                (when (= "question" (m :type))
                  (def miss (daemon-request socket {:type "cancel" :session "other"} (fn [_] nil)))
                  (assert (= false (miss :cancelled)))
                  (assert ((daemon-request socket {:type "cancel" :session "s"} (fn [_] nil)) :cancelled))))))
    (assert (= "aborted" (done :status)) (string/format "%q" seen))
    (assert (find |(and (= "question-closed" ($ :type)) (= "cancelled" ($ :status))) seen))
    (assert (= "changed" (string (slurp (string work "/a.txt")))) "a cancelled question restores nothing")
    # Two sessions' turns run at once, each with an open question: each question reaches
    # only its own connection, and cancelling one session leaves the other's turn alone.
    (spit (string work "/a.txt") "original")
    (def p-question (ev/chan 1))
    (def p-done (ev/chan 1))
    (ev/go (fn []
             (def [done seen] (turn "p" (ask-snippet `"Which store?" :choices ["sqlite" "pg"]`)
                                    |(when (= "question" ($ :type)) (ev/give p-question $))))
             (ev/give p-done [done seen])))
    (def [done seen]
      (turn "s" restore-snippet
            (fn [m]
              (when (= "question" (m :type))
                (def theirs (ev/take p-question))
                (assert (not= (m :id) (theirs :id)))
                ((m :send) {:type "answer" :id (theirs :id) :answer "sqlite"})
                (assert ((daemon-request socket {:type "cancel" :session "s"} (fn [_] nil)) :cancelled))
                ((theirs :send) {:type "answer" :id (theirs :id) :answer "pg"})))))
    (assert (= "aborted" (done :status)) (string/format "%q" seen))
    (assert (find |(= "answer-refused" ($ :type)) seen) "another session's question is refused here")
    (assert (= "changed" (string (slurp (string work "/a.txt")))))
    (def [p-result p-seen] (ev/take p-done))
    (assert (= "complete" (p-result :status)) (string/format "%q" p-seen))
    (assert (string/find "saw: answered/pg" (said p-seen)) (said p-seen))
    # A running cell (a native command, off the event loop) is cancelled promptly.
    (var started (os/clock :monotonic))
    (def slow (daemon-request socket {:type "prompt" :session "sh" :text `RUN:(bash "touch started; sleep 20")` :cwd work
                                      :provider "script" :model "m" :access "shell"}
                              |(when (= "tool" ($ :type))
                                 # Once the command runs:
                                 (while (not (os/stat (string work "/started"))) (ev/sleep 0.01))
                                 (assert ((daemon-request socket {:type "cancel" :session "sh"} (fn [_] nil)) :cancelled)))))
    (os/rm (string work "/started"))
    (assert (= "aborted" (slow :status)) (string/format "%q" slow))
    (assert (< (- (os/clock :monotonic) started) 10) "the command was stopped")
    # A streaming turn is cancelled from another connection well before the model ends it.
    (set started (os/clock :monotonic))
    (def cancelled (daemon-request socket {:type "prompt" :session "g" :text "hi" :cwd work :provider "gate" :model "m"}
                                   |(when (= "text" ($ :type))
                                      (assert ((daemon-request socket {:type "cancel" :session "g"} (fn [_] nil)) :cancelled)))))
    (assert (= "aborted" (cancelled :status)) (string/format "%q" cancelled))
    (assert (< (- (os/clock :monotonic) started) 4) "cancelled before the gate's own end")
    (assert (= false ((daemon-request socket {:type "cancel" :session "g"} (fn [_] nil)) :cancelled)) "no turn runs")
    # The next turn of that session is not affected by the earlier cancel.
    (def [after _] (turn "g" "hello" (fn [_] nil)))
    (assert (= "complete" (after :status)))

    # The line client answers with a line on stdin.
    (spit (string work "/a.txt") "original")
    (def line-client (os/spawn ["/bin/sh" "-c" `cd "$0" && exec "$@"` work (os/getenv "OMP_BIN") "ask" "--socket" socket
                                "--provider" "script" "--model" "m" "--session" "s" restore-snippet]
                               :pe (merge child-env {:in :pipe :out :pipe :err :pipe})))
    (:write (line-client :in) "no\n")
    (def line-out (string (:read (line-client :out) :all)))
    (def line-err (string (:read (line-client :err) :all)))
    (assert (= 0 (os/proc-wait line-client)) line-err)
    (assert (string/find "declined 0" line-out) line-out)
    (assert (and (string/find "Type yes to approve" line-err) (not (string/find "\e[2J" line-err))) line-err)
    # It answers a form question by question, a line each, with the shared syntax.
    (def form-client (os/spawn ["/bin/sh" "-c" `cd "$0" && exec "$@"` work (os/getenv "OMP_BIN") "ask" "--socket" socket
                                "--provider" "script" "--model" "m" "--session" "s" form-snippet]
                               :pe (merge child-env {:in :pipe :out :pipe :err :pipe})))
    (:write (form-client :in) "2 # it scales\n1,3\nmaybe\ny\ny s\n\x1b[2Jprime\n")
    (def form-out (string (:read (form-client :out) :all)))
    (def form-err (string (:read (form-client :err) :all)))
    (assert (= 0 (os/proc-wait form-client)) form-err)
    (assert (string/find `answered|pg|@["janet" "rust"]|true|@[true :skip]|^[[2Jprime|db=pg:it scales` form-out) form-out)
    (assert (not (string/find "\e" (string form-out form-err))) "every text is sanitized on the client")
    (each expected ["(1/5)" "2) Postgres - a server" "(recommended: sqlite)" "card 2: b.txt" "(answer yes or no)" "Setup *now*"]
      (assert (string/find expected form-err) (string expected " missing: " form-err)))

    # `tui --socket`: attached to the daemon, streams the turn, answers the question inline,
    # and Ctrl-C cancels a running turn.
    (spit (string work "/a.txt") "original")
    (def tui (os/spawn ["/bin/sh" "-c" `cd "$0" && exec "$@"` work (os/getenv "OMP_BIN") "tui" "--socket" socket
                        "--provider" "script" "--model" "m" "--session" "t" "--access" "write" "--restore-checkpoints" "yes"]
                       :pe (merge child-env {:in :pipe :out :pipe :err :pipe})))
    (def out @"")
    (:write (tui :in) (string restore-snippet "\r"))
    (assert (read-until tui out "Type yes to approve") out)
    (assert (not (string/find "\e[2J" out)) "question text is escaped")
    (assert (string/find "question · Enter answers" out))
    (:write (tui :in) "yes\r")
    (assert (read-until-idle tui out "restored 1") out)
    (assert (= "original" (string (slurp (string work "/a.txt")))))
    # A form in the TUI: each question in turn; a line that does not fit is shown as an
    # error and asked again; Enter alone takes the recommended answer.
    (:write (tui :in) (string form-snippet "\r"))
    (assert (read-until tui out "Esc declines") out)
    (:write (tui :in) "\r")
    (assert (read-until tui out "(2/5)") out)
    (:write (tui :in) "zig # fast\r")
    (assert (read-until tui out "a note (after #) goes with one of the choices") out)
    (:write (tui :in) "\x15odin\r")
    (assert (read-until tui out "(3/5)") out)
    (:write (tui :in) "n\r")
    (:write (tui :in) "n n\r")
    (:write (tui :in) "ok\r")
    (assert (read-until-idle tui out "saw: answered") out)
    (assert (string/find `saw: answered|sqlite|@["odin"]|false|@[false false]|ok|` out) out)
    (:write (tui :in) "\x03")
    (:read (tui :out) :all out)
    (assert (= 0 (os/proc-wait tui)) (string (:read (tui :err) :all)))

    # History: a bounded, sanitized summary of the named session only (open in the daemon,
    # or its durable log); a re-attached TUI shows it before the new turn.
    (def h (daemon-request socket {:type "history" :session "t"} (fn [_] nil)))
    (assert (= "history" (h :type)) (string/format "%q" h))
    (assert (find |(and (= "tool" ($ :kind)) (string/find "restored 1" ($ :text))) (h :entries)) (string/format "%q" h))
    (assert (not (find |(string/find "\e" (string ($ :text))) (h :entries))))
    (assert (not (find |(string/find "touch started" (string ($ :text))) (h :entries))) "nothing of another session")
    (assert (= "error" ((daemon-request socket {:type "history" :session "../d"} (fn [_] nil)) :type)))
    (def none (daemon-request socket {:type "history" :session "never-used"} (fn [_] nil)))
    (assert (and (empty? (none :entries)) (= 0 (none :total))))
    # A session the daemon has not opened: read from its OMP session file (of the daemon's cwd).
    (def offline (open-session-context nil :dirs (data-dirs :cwd (os/cwd) :env {"HOME" data})))
    (record-entry offline {:role :user :content [{:type :text :text "from the \e[2Jlog"}]})
    (sync-context offline)
    (assert (= "from the ^[[2Jlog" (get-in (daemon-request socket {:type "history" :session (get-in offline [:omp :session-id])} (fn [_] nil)) [:entries 0 :text])))
    (def reattached (os/spawn [(os/getenv "OMP_BIN") "tui" "--socket" socket "--provider" "script" "--model" "m" "--session" "t"]
                              :pe (merge child-env {:in :pipe :out :pipe :err :pipe})))
    (def reattached-out @"")
    (assert (read-until reattached reattached-out "[end of earlier history]") reattached-out)
    (assert (string/find "saw: restored 1" reattached-out) reattached-out)
    (:write (reattached :in) "\x03")
    (:read (reattached :out) :all reattached-out)
    (assert (= 0 (os/proc-wait reattached)) (string (:read (reattached :err) :all)))

    (def gated (os/spawn [(os/getenv "OMP_BIN") "tui" "--socket" socket "--provider" "gate" "--model" "m" "--session" "tg"]
                         :pe (merge child-env {:in :pipe :out :pipe :err :pipe})))
    (def gated-out @"")
    (:write (gated :in) "hi\r")
    (assert (read-until gated gated-out "first") gated-out)
    (:write (gated :in) "\x03")
    (assert (read-until gated gated-out "[cancelled]" 4) gated-out)
    (assert (read-until-idle gated gated-out "[cancelled]") gated-out)
    (assert (not (string/find "timed out" gated-out)))
    (:write (gated :in) "\x03")
    (:read (gated :out) :all gated-out)
    (assert (= 0 (os/proc-wait gated)) (string (:read (gated :err) :all))))

  # An unanswered confirmation times out and declines.
  (def short-socket (string data "/short.sock"))
  (def short (start-daemon short-socket "--question-timeout" "1"))
  (defer (do (os/proc-kill short) (os/proc-wait short))
    (spit (string work "/a.txt") "original")
    (def seen @[])
    (daemon-request short-socket {:type "prompt" :session "s" :cwd work :provider "script" :model "m"
                                  :access "write" :restore-checkpoints true
                                  :text `RUN:(def c (checkpoint "t")) (fs-write "a.txt" "changed") ((checkpoint :restore (c :id)) :status)`}
                    |(array/push seen $))
    (assert (find |(and (= "question-closed" ($ :type)) (= "timed_out" ($ :status))) seen))
    (assert (find |(and (= "text" ($ :type)) (string/find "saw: declined" ($ :delta))) seen) (string/format "%q" seen))
    (assert (= "changed" (string (slurp (string work "/a.txt")))))
    # A cell's own timeout gives the default (here within the daemon's 1 s limit).
    (def asked @[])
    (daemon-request short-socket {:type "prompt" :session "s" :cwd work :provider "script" :model "m"
                                  :text `RUN:(let [r (ask "Name?" :default "x" :timeout 1)] (string (r :status) "/" (r :answer)))`}
                    |(array/push asked $))
    (assert (find |(and (= "text" ($ :type)) (string/find "saw: timed_out/x" ($ :delta))) asked) (string/format "%q" asked)))
  (print "Question fixtures passed"))
