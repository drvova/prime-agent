# Questions through the daemon (agent/daemon.janet, store.odin questions_to_host): a cell's
# confirmation (checkpoint restore) or `ask` reaches the client whose turn runs and only
# that connection's answer settles it; decline, timeout, wrong ids, other connections,
# disconnects and cancels; cells cannot answer; `tui --socket` attached to `serve`.
(def port (or (os/getenv "PRIME_TEST_PORT") "18471"))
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
(def child-env {"PRIME_ROOT" (os/cwd) "PRIME_DATA" data "PRIME_TEST_KEY" "test-secret" "PI_OFFLINE" "1"
                "PRIME_CREDENTIAL_BINDINGS" (string "PRIME_TEST_KEY=" origin)
                "PRIME_APPROVE_WITHOUT_TTY" "yes" "HOME" data "COLUMNS" "100" "LINES" "30"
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
  (def daemon (os/spawn [(os/getenv "PRIME_ODIN") "serve" "--socket" socket ;args] :pe (merge child-env {:err :pipe})))
  (var up false)
  (for attempt 0 400 (unless up (set up (truthy? (os/stat socket))) (unless up (os/sleep 0.025))))
  (assert up "daemon did not start")
  daemon)

(def server (os/spawn [(os/getenv "PRIME_ODIN") "agent/json.janet" "tests/http-server.janet"] :p))
(defer (do (os/proc-kill server) (os/proc-wait server) (remove-tree data))
  (var ready false)
  (for attempt 0 200
    (unless ready
      (set ready (= 200 ((http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)))
      (unless ready (os/sleep 0.025))))
  (assert ready "fixture server did not start")
  (os/mkdir data)
  (os/mkdir work)
  # A cell outside the daemon (file mode, no question routing): ask has nobody.
  (def plain (open-eval-session :timeout 5))
  (def asked (eval-cell plain `(let [r (ask "Which store?" :choices ["sqlite" "pg"] :default "sqlite")] (string (r :status) "/" (r :answer)))`))
  (assert (= "no_user/sqlite" (asked :value)) (string/format "%q" asked))
  (assert (string/find "a choice question needs at least two choices" ((eval-cell plain `(ask "q" :choices ["one"])`) :error)))
  # Cells cannot reach host natives, nor smuggle an answer into a request.
  (assert (not ((eval-cell plain `(native/session-answer 1 true "yes")`) :ok)))
  (assert (string/find "unknown capability" ((eval-cell plain `(cap/call "checkpoint-restore" "0123456789ab" "yes")`) :error)))
  # The full ask (Rust's `ask` with `question`/`choice`): nobody to ask gives every
  # question's recommended answer; questions are checked natively wherever they are asked.
  (def form-no-user (eval-cell plain `(let [r (ask [(question :db "Which store?" :choices ["sqlite" (choice "pg" "Postgres" :description "a server")] :recommended "pg")
                                                   (question :ok "Proceed?" :kind :yes-no :recommended false)
                                                   (question :langs "Languages?" :kind :multi :choices ["janet" "odin"] :recommended ["odin"])
                                                   (question :cards "Keep?" :kind :deck :cards ["a" "b"] :recommended [true :skip])
                                                   (question :name "Name?")])]
                                         (string/format "%s %s %j %j %j %j" (r :status) (get-in r [:answers :db]) (get-in r [:answers :ok])
                                                        (get-in r [:answers :langs]) (get-in r [:answers :cards]) (get-in r [:answers :name])))`))
  (assert (= `no_user pg false @["odin"] @[true :skip] nil` (form-no-user :value)) (string/format "%q" form-no-user))
  (assert (= "no_user/@[\"a\" \"b\"]" ((eval-cell plain `(let [r (ask "Which?" :choices ["a" "b" "c"] :multi true :default ["a" "b"])] (string/format "%s/%j" (r :status) (r :answer)))`) :value)))
  (each [code message] [[`(ask [(question :a "x") (question :a "y")])` "keys must be distinct"]
                        [`(ask [(question :a "x" :kind :deck)])` "a deck holds 1 to 50 cards"]
                        [`(ask [(question :a "x" :kind :deck :cards ["a" "b"] :recommended [true])])` "ask default does not fit the question"]
                        [`(ask "x" :choices ["a" "a"])` "ask choices must be distinct"]
                        [`(ask [{:key "a" :text "x" :kind :text} {:text "y" :kind :text :key "b"}] :choices ["a" "b"])` "takes no :choices"]
                        [`(cap/call "ask" (json-encode {:items [{:text "x" :kind "text"} {:text "y" :kind "text"}]}))` "each question of a form has a key"]
                        [`(cap/call "ask" (json-encode {:items (seq [i :range [0 21]] {:key (string i) :text "x" :kind "text"})}))` "at most 20 questions"]
                        [`(native/ask-check "{}" "{}")` "unavailable"]]
    (def r (eval-cell plain code))
    (assert (and (not (r :ok)) (string/find message (r :error))) (string/format "%s: %q" code r)))
  # The line syntax every client shares (native, host only): numbers, values, labels, typed
  # answers, notes after '#', yes/no and decks.
  (def q (json-encode {:items [{:key "db" :text "Which?" :kind "single" :choices [{:value "sqlite"} {:value "pg" :label "Postgres"}]}
                               {:key "l" :text "Langs?" :kind "multi" :choices [{:value "janet"} {:value "odin"}]}
                               {:key "ok" :text "Go?" :kind "yes_no"}
                               {:key "c" :text "Keep?" :kind "deck" :cards ["a" "b" "c"]}]}))
  (assert (deep= @{:answer @["pg"] :note "it scales"} (native/ask-parse q 0 "2 # it scales")))
  (assert (deep= @{:answer @["pg"]} (native/ask-parse q 0 "postgres")))
  (assert (deep= @{:answer @["mysql"]} (native/ask-parse q 0 "mysql")) "a typed answer of the user's own")
  (assert ((native/ask-parse q 0 "mysql # why") :error) "a note goes with a choice")
  (assert (deep= @{:answer @["janet" "odin" "zig"]} (native/ask-parse q 1 "1, odin, zig")))
  (assert ((native/ask-parse q 1 "zig, c") :error) "at most one typed answer")
  (assert (deep= @{:answer @["no"]} (native/ask-parse q 2 "N")))
  (assert ((native/ask-parse q 2 "maybe") :error))
  (assert (deep= @{:answer @["yes" "skip" "no"]} (native/ask-parse q 3 "y s n")))
  (assert ((native/ask-parse q 3 "y n") :error) "one per card")
  (assert ((native/ask-parse q 9 "y") :error))
  (assert (nil? (native/ask-check q (json-encode {:answer "pg" :more [["janet"] "yes" ["no" "no" "skip"]] :notes [{:item 0 :choice "pg" :note "n"}]}))))
  (each [reply why] [[{:answer "pg" :more [["janet"] "yes"]} "a deck answer"]
                     [{:answer "pg" :more [["janet"] "maybe" ["no" "no" "no"]]} "yes/no"]
                     [{:answer "pg" :more [["janet"] "yes" ["no" "no" "no"] "extra"]} "more questions than the form asks"]
                     [{:answer "pg" :more [["janet"] "yes" ["no" "no" "no"]] :notes [{:item 0 :choice "mysql" :note "n"}]} "not one of the choices"]
                     [{:answer "pg" :more [["janet"] "yes" ["no" "no" "no"]] :notes [{:item 0 :choice "pg" :note " "}]} "a note is 1 to"]
                     [{:answer 3} "an answer is a string"]]
    (def got (native/ask-check q (json-encode reply)))
    (assert (and got (string/find why got)) (string/format "%q: %q" reply got)))
  (close-eval-session plain)
  (spit (string data "/providers.jdn")
        (string/format "%j" [{:id :script :protocol :openai-chat :endpoint (string origin "/script")
                              :credential "PRIME_TEST_KEY"}
                             {:id :gate :protocol :openai-chat :endpoint (string origin "/gate")
                              :credential "PRIME_TEST_KEY"}]))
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
    (def restore-cell `RUN:(def c (checkpoint "base\e[2J")) (fs-write "a.txt" "changed") (let [r (checkpoint :restore (c :id))] (string (r :status) " " (r :restored)))`)
    (spit (string work "/a.txt") "original")

    # Approved: the question names the change; only this connection's "yes" restores.
    (def [done seen] (turn "s" restore-cell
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
      (turn "s" restore-cell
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

    # A client that goes away: nobody answers (no_user), not the unattended test switch.
    (spit (string work "/a.txt") "original")
    (def conn (net/connect :unix socket))
    (:write conn (string (json-encode {:type "prompt" :session "s" :text `RUN:(def c (checkpoint "x")) (fs-write "a.txt" "gone") (def r ((checkpoint :restore (c :id)) :status))`
                                       :cwd work :provider "script" :model "m"}) "\n"))
    (def buf @"")
    (while (and (not (string/find `"question"` buf)) (:read conn 4096 buf)))
    (:close conn)
    (def [_ seen] (turn "s" "RUN:r" (fn [_] nil)))
    (assert (string/find "saw: no_user" (said seen)) (said seen))
    (assert (= "gone" (string (slurp (string work "/a.txt")))))

    # The cell's ask: choices reach the client; the answer is the cell's; a timeout gives
    # the default.
    (defn ask-cell [& args] (string/format "RUN:(let [r (ask %s)] (string (r :status) \"/\" (r :answer)))" (string/join args " ")))
    (def [_ seen] (turn "s" (ask-cell `"Which store?" :choices ["sqlite" "pg"] :default "sqlite"`)
                          |(when (= "question" ($ :type)) (($ :send) {:type "answer" :id ($ :id) :answer "pg"}))))
    (def q (find |(= "question" ($ :type)) seen))
    (assert (and (= "ask" (q :kind)) (= "Which store?" (q :text)) (deep= @["sqlite" "pg"] (q :choices))))
    (assert (string/find "saw: answered/pg" (said seen)) (said seen))
    # Review 4: a cell cannot shorten its question below the minimum timeout (5 s here),
    # nor ask more than MAX_CELL_QUESTIONS (16) questions in one cell.
    (def [_ seen] (turn "s" `RUN:((json-decode (cap/call "ask" (json-encode {:items [{:text "Quick?" :kind "text"}] :timeout 0.001}))) :status)`
                        |(when (= "question" ($ :type)) (ev/sleep 1.2) (($ :send) {:type "answer" :id ($ :id) :answer "late"}))))
    (assert (string/find "saw: answered" (said seen)) (said seen))
    (def [_ seen] (turn "s" `RUN:(var n 0) (def r (try (do (repeat 20 (ask "Again?") (++ n)) "no limit") ([e] e))) (string n " " r)`
                        |(when (= "question" ($ :type)) (($ :send) {:type "answer" :id ($ :id) :answer "ok"}))))
    (assert (string/find "saw: 16 " (said seen)) (said seen))
    (assert (string/find "too many questions" (said seen)) (said seen))
    (def [_ seen] (turn "s" (ask-cell `"Name?"`) |(when (= "question" ($ :type)) (($ :send) {:type "answer" :id ($ :id)}))))
    (assert (string/find "saw: declined/" (said seen)) (said seen))

    # A form over the protocol: every question reaches the client with its kind, choices,
    # cards and context; an answer that does not fit is refused natively and the question
    # stays open; the fitting one (with a note) is what the cell reads.
    (def form-cell `RUN:(def r (ask [(question :db "Which store?" :choices ["sqlite" (choice "pg" "Postgres" :description "a server")] :recommended "sqlite")
                                     (question :langs "Languages?" :kind :multi :choices ["janet" "odin" "rust"])
                                     (question :go "Proceed?" :kind :yes-no)
                                     (question :cards "Keep these?" :kind :deck :cards ["a.txt" "b.txt"])
                                     (question :name "Name it")] :context "Setup *now*"))
                    (string/format "%s|%s|%j|%j|%j|%s|%s" (r :status) (string (get-in r [:answers :db])) (get-in r [:answers :langs])
                                   (get-in r [:answers :go]) (get-in r [:answers :cards]) (string (get-in r [:answers :name]))
                                   (string/join (map |(string ($ :question) "=" ($ :choice) ":" ($ :note)) (r :notes)) ";"))`)
    (def [_ seen] (turn "s" form-cell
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
    (def [_ seen] (turn "s" form-cell |(when (= "question" ($ :type)) (($ :send) {:type "answer" :id ($ :id) :answer nil}))))
    (assert (string/find "saw: declined||nil|nil|nil||" (said seen)) (said seen))
    (def [_ seen] (turn "s" `RUN:(let [r (ask "Which?" :choices ["a" "b" "c"] :multi true)] (string/format "%s/%j" (r :status) (r :answer)))`
                        |(when (= "question" ($ :type)) (($ :send) {:type "answer" :id ($ :id) :answer ["a" "c"]}))))
    (assert (string/find `saw: answered/@["a" "c"]` (said seen)) (said seen))

    # Cancel: only the named session's running turn; the open question settles cancelled.
    (def [done seen]
      (turn "s" restore-cell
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
             (def [done seen] (turn "p" (ask-cell `"Which store?" :choices ["sqlite" "pg"]`)
                                    |(when (= "question" ($ :type)) (ev/give p-question $))))
             (ev/give p-done [done seen])))
    (def [done seen]
      (turn "s" restore-cell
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
    (def line-client (os/spawn ["/bin/sh" "-c" `cd "$0" && exec "$@"` work (os/getenv "PRIME_ODIN") "ask" "--socket" socket
                                "--provider" "script" "--model" "m" "--session" "s" restore-cell]
                               :pe (merge child-env {:in :pipe :out :pipe :err :pipe})))
    (:write (line-client :in) "no\n")
    (def line-out (string (:read (line-client :out) :all)))
    (def line-err (string (:read (line-client :err) :all)))
    (assert (= 0 (os/proc-wait line-client)) line-err)
    (assert (string/find "declined 0" line-out) line-out)
    (assert (and (string/find "Type yes to approve" line-err) (not (string/find "\e[2J" line-err))) line-err)
    # It answers a form question by question, a line each, with the shared syntax.
    (def form-client (os/spawn ["/bin/sh" "-c" `cd "$0" && exec "$@"` work (os/getenv "PRIME_ODIN") "ask" "--socket" socket
                                "--provider" "script" "--model" "m" "--session" "s" form-cell]
                               :pe (merge child-env {:in :pipe :out :pipe :err :pipe})))
    (:write (form-client :in) "2 # it scales\n1,3\nmaybe\ny\ny s\n\x1b[2Jprime\n")
    (def form-out (string (:read (form-client :out) :all)))
    (def form-err (string (:read (form-client :err) :all)))
    (assert (= 0 (os/proc-wait form-client)) form-err)
    (assert (string/find `answered|pg|@["janet" "rust"]|true|@[true :skip]|^[[2Jprime|db=pg:it scales` form-out) form-out)
    (assert (not (string/find "\e" (string form-out form-err))) "every text is sanitized on the client")
    (each expected ["(1/5)" "2) Postgres - a server" "(recommended: sqlite)" "card 2: b.txt" "(answer yes or no)" "Setup *now*"]
      (assert (string/find expected form-err) (string expected " missing: " form-err)))

    # `run` is a client of a daemon in its own process: the same line client answers on
    # stdin (a form question by question, sanitized and quoted under a header), a
    # confirmation's "yes" restores, and the unattended test answer never applies.
    (defn run-with [input & args]
      (def proc (os/spawn ["/bin/sh" "-c" `cd "$0" && exec "$@"` work (os/getenv "PRIME_ODIN") "run"
                           "--provider" "script" "--model" "m" ;args]
                          :pe (merge child-env {:in :pipe :out :pipe :err :pipe})))
      (when input (:write (proc :in) input))
      (:close (proc :in))
      (def out (string (:read (proc :out) :all)))
      (def err (string (:read (proc :err) :all)))
      {:exit (os/proc-wait proc) :out out :err err})
    (def run-form (run-with "2 # it scales\n1,3\nmaybe\ny\ny s\n\x1b[2Jprime\n" "--session" "r" form-cell))
    (assert (= 0 (run-form :exit)) (run-form :err))
    (assert (string/find `answered|pg|@["janet" "rust"]|true|@[true :skip]|^[[2Jprime|db=pg:it scales` (run-form :out)) (run-form :out))
    (assert (not (string/find "\e" (string (run-form :out) (run-form :err)))) "every text is sanitized under run")
    (each expected ["[question from the agent]" "  | Setup *now*" "  | (1/5)" "2) Postgres - a server" "(recommended: sqlite)"
                    "card 2: b.txt" "(answer yes or no)"]
      (assert (string/find expected (run-form :err)) (string expected " missing: " (run-form :err))))
    (spit (string work "/a.txt") "original")
    (def run-restore (run-with "yes\n" "--session" "r" "--access" "write" "--restore-checkpoints" "yes" restore-cell))
    (assert (string/find "saw: restored 1" (run-restore :out)) (string (run-restore :out) (run-restore :err)))
    (assert (and (string/find "Type yes to approve" (run-restore :err)) (not (string/find "\e[2J" (run-restore :err)))))
    (assert (= "original" (string (slurp (string work "/a.txt")))))
    # Ninth review: without the test-only switch a confirmation is answered only on a
    # terminal: a piped "yes" (here not even read) restores nothing, natively no_user.
    (defn piped [env input & args]
      (def proc (os/spawn ["/bin/sh" "-c" `cd "$0" && exec "$@"` work (os/getenv "PRIME_ODIN") ;args]
                          :pe (merge child-env env {:in :pipe :out :pipe :err :pipe})))
      (:write (proc :in) input)
      (:close (proc :in))
      (def out (string (:read (proc :out) :all)))
      (def err (string (:read (proc :err) :all)))
      {:exit (os/proc-wait proc) :out out :err err})
    (spit (string work "/a.txt") "original")
    (def run-piped (piped {"PRIME_APPROVE_WITHOUT_TTY" "no"} "yes\n" "run" "--provider" "script" "--model" "m"
                          "--session" "r" "--access" "write" "--restore-checkpoints" "yes" restore-cell))
    (assert (string/find "saw: no_user 0" (run-piped :out)) (string (run-piped :out) (run-piped :err)))
    (assert (string/find "[not a terminal: nobody to approve]" (run-piped :err)) (run-piped :err))
    (assert (= "changed" (string (slurp (string work "/a.txt")))))
    # chat's queued prompt lines stay prompts: the "yes" after the restore is the next prompt.
    (spit (string work "/a.txt") "original")
    (def chat-piped (piped {"PRIME_APPROVE_WITHOUT_TTY" "no"} (string restore-cell "\nyes\n/exit\n")
                           "chat" "--provider" "script" "--model" "m" "--session" "c" "--access" "write"
                           "--restore-checkpoints" "yes"))
    (assert (string/find "saw: no_user 0" (chat-piped :out)) (string (chat-piped :out) (chat-piped :err)))
    (assert (string/find "echo: yes" (chat-piped :out)) (chat-piped :out))
    (assert (= "changed" (string (slurp (string work "/a.txt")))))
    (spit (string work "/a.txt") "original")
    # At the end of input nobody is there: no_user, the recommended answer, and later
    # questions of the turn are not asked; the test-only unattended "yes" restores nothing.
    (def run-eof (run-with nil "--session" "r" (ask-cell `"Which store?" :choices ["sqlite" "pg"] :default "pg"`)))
    (assert (string/find "saw: no_user/pg" (run-eof :out)) (string (run-eof :out) (run-eof :err)))
    (def run-unattended (run-with nil "--session" "r" "--access" "write" "--restore-checkpoints" "yes" restore-cell))
    (assert (string/find "saw: no_user 0" (run-unattended :out)) (string (run-unattended :out) (run-unattended :err)))
    (assert (= "changed" (string (slurp (string work "/a.txt")))))
    # Ctrl-C (SIGINT) while a question is open cancels it and the turn.
    (def interrupted (os/spawn ["/bin/sh" "-c" `cd "$0" && exec "$@"` work (os/getenv "PRIME_ODIN") "run"
                                "--provider" "script" "--model" "m" "--session" "r" (ask-cell `"Name?"`)]
                               :pe (merge child-env {:in :pipe :out :pipe :err :pipe})))
    (def interrupted-err @"")
    (def asked-at (ev/chan 1))
    (ev/go (fn [] (try (ev/with-deadline 30 (while (and (not (string/find "(empty declines): " interrupted-err))
                                                        (:read (interrupted :err) 4096 interrupted-err))))
                    ([_] nil))
             (ev/give asked-at true)))
    (ev/take asked-at)
    (assert (string/find "(empty declines): " interrupted-err) interrupted-err)
    (os/proc-kill interrupted false :int)
    (def interrupted-out (string (:read (interrupted :out) :all)))
    (:read (interrupted :err) :all interrupted-err)
    (assert (= 1 (os/proc-wait interrupted)) (string interrupted-out interrupted-err))
    (assert (string/find "[question cancelled]" interrupted-err) interrupted-err)
    (assert (string/find "[aborted;" interrupted-err) interrupted-err)
    (:close (interrupted :in))

    # `tui --socket`: attached to the daemon, streams the turn, answers the question inline,
    # and Ctrl-C cancels a running turn.
    (spit (string work "/a.txt") "original")
    (def tui (os/spawn ["/bin/sh" "-c" `cd "$0" && exec "$@"` work (os/getenv "PRIME_ODIN") "tui" "--socket" socket
                        "--provider" "script" "--model" "m" "--session" "t" "--access" "write" "--restore-checkpoints" "yes"]
                       :pe (merge child-env {:in :pipe :out :pipe :err :pipe})))
    (def out @"")
    (:write (tui :in) (string restore-cell "\r"))
    (assert (read-until tui out "Type yes to approve") out)
    (assert (not (string/find "\e[2J" out)) "question text is escaped")
    (assert (string/find "question · Enter answers" out))
    (:write (tui :in) "yes\r")
    (assert (read-until-idle tui out "restored 1") out)
    (assert (= "original" (string (slurp (string work "/a.txt")))))
    # A form in the TUI: each question in turn; a line that does not fit is shown as an
    # error and asked again; Enter alone takes the recommended answer.
    (:write (tui :in) (string form-cell "\r"))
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
    (spit (string data "/sessions/offline.jdn") (string/format "%j\n" [:entry 0 {:role :user :content [{:type :text :text "from the \e[2Jlog"}]} nil]))
    (assert (= "from the ^[[2Jlog" (get-in (daemon-request socket {:type "history" :session "offline"} (fn [_] nil)) [:entries 0 :text])))
    (def reattached (os/spawn [(os/getenv "PRIME_ODIN") "tui" "--socket" socket "--provider" "script" "--model" "m" "--session" "t"]
                              :pe (merge child-env {:in :pipe :out :pipe :err :pipe})))
    (def reattached-out @"")
    (assert (read-until reattached reattached-out "[end of earlier history]") reattached-out)
    (assert (string/find "saw: restored 1" reattached-out) reattached-out)
    (:write (reattached :in) "\x03")
    (:read (reattached :out) :all reattached-out)
    (assert (= 0 (os/proc-wait reattached)) (string (:read (reattached :err) :all)))

    (def gated (os/spawn [(os/getenv "PRIME_ODIN") "tui" "--socket" socket "--provider" "gate" "--model" "m" "--session" "tg"]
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
