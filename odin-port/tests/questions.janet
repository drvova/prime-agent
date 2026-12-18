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
(def child-env {"PRIME_ROOT" (os/cwd) "PRIME_DATA" data "PRIME_TEST_KEY" "test-secret"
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
  (assert (string/find "choices are 2 to 20" ((eval-cell plain `(ask "q" :choices ["one"])`) :error)))
  # Cells cannot reach host natives, nor smuggle an answer into a request.
  (assert (not ((eval-cell plain `(native/session-answer 1 true "yes")`) :ok)))
  (assert (string/find "unknown capability" ((eval-cell plain `(cap/call "checkpoint-restore" "0123456789ab" "yes")`) :error)))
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
    (def [_ seen] (turn "s" `RUN:((json-decode (cap/call "ask" (json-encode {:text "Quick?" :timeout 0.001}))) :status)`
                        |(when (= "question" ($ :type)) (ev/sleep 1.2) (($ :send) {:type "answer" :id ($ :id) :answer "late"}))))
    (assert (string/find "saw: answered" (said seen)) (said seen))
    (def [_ seen] (turn "s" `RUN:(var n 0) (def r (try (do (repeat 20 (ask "Again?") (++ n)) "no limit") ([e] e))) (string n " " r)`
                        |(when (= "question" ($ :type)) (($ :send) {:type "answer" :id ($ :id) :answer "ok"}))))
    (assert (string/find "saw: 16 " (said seen)) (said seen))
    (assert (string/find "too many questions" (said seen)) (said seen))
    (def [_ seen] (turn "s" (ask-cell `"Name?"`) |(when (= "question" ($ :type)) (($ :send) {:type "answer" :id ($ :id)}))))
    (assert (string/find "saw: declined/" (said seen)) (said seen))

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
    (:write (tui :in) "\x03")
    (:read (tui :out) :all out)
    (assert (= 0 (os/proc-wait tui)) (string (:read (tui :err) :all)))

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
