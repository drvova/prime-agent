# The full-screen UI (agent/tui.janet): pure rendering, input decoding and editing, then
# `prime-odin tui` end to end against the loopback fixture server, headless over pipes
# and, when `script` is available, on a pseudo-terminal (raw mode, Ctrl-C cancelling).

(defn texts [state] (map |($ 1) ((tui-render state) :lines)))
(defn screen [state] (string/join (texts state) "\n"))

# Sanitizing: model output cannot reach the terminal as control sequences.
(assert (= "a^[[2Jb^Gc" (tui-sanitize "a\e[2Jb\x07c")))
(assert (= "^[]0;title^G" (tui-sanitize "\e]0;title\a")))
(assert (= "x\\u009b1mx" (tui-sanitize "x\u009b1mx")) "8-bit CSI (C1) is escaped")
(assert (= "\\xff\\xc3!" (tui-sanitize "\xff\xc3!")) "invalid UTF-8 is escaped")
(assert (= "\\u202e" (tui-sanitize "‮")) "bidirectional overrides are escaped")
(assert (= "line\n    tab é 漢" (tui-sanitize "line\n\ttab é 漢")))
(def hostile (tui-state {:session "s" :provider "p" :model "m"}))
(tui-message hostile {:type "text" :delta "ok \e[2J\e]52;c;cGF3bmVk\a\r done"})
(tui-message hostile {:type "tool" :name "ev\eal"})
(tui-message hostile {:type "tool-result" :name "ev\eal" :text "\e[31mred"})
(tui-message hostile {:type "error" :error "bad\e[H"})
(def frame (string (tui-frame (tui-render hostile))))
(each forbidden ["\e[2J" "\e]52" "\a" "\r" "\e[31mred" "\e[H"] (assert (not (string/find forbidden frame)) forbidden))
(assert (string/find "ok ^[[2J^[]52;c;cGF3bmVk^G^M done" frame))

# Width and wrapping.
(assert (= 5 (tui-width "漢字a")))
(assert (deep= @["hello" "world this" "is a test"] (tui-wrap "hello world this is a test" 10)))
(assert (deep= @["abcd" "efgh" "ij"] (tui-wrap "abcdefghij" 4)) "long words are cut")
(assert (deep= @["漢字" "漢字"] (tui-wrap "漢字漢字" 5)) "wide characters are not split")
(assert (deep= @["a" "" "b"] (tui-wrap "a\n\nb" 10)))
(assert (= "abc…" (tui-truncate "abcdefgh" 4)))
(assert (= "abc" (tui-truncate "abc" 4)))

# Review 4: an answer is only what was typed after its own question was shown. Text typed
# for an ask that timed out does not carry over to the confirmation that follows it, and
# keys typed between questions are held back (locked) instead of answering the next one.
(def qs (tui-state {:session "work" :provider "openai" :model "gpt-5"}))
(tui-message qs {:type "question" :id "q1" :kind "ask" :text "Continue? type yes"})
(tui-key qs "yes")
(tui-message qs {:type "question-closed" :id "q1" :status "timed_out"})
(assert (and (= "" (qs :input)) (qs :locked) (nil? (qs :question))) "closing a question clears and locks the input")
(tui-message qs {:type "question" :id "q2" :kind "confirm" :text "Restore?"})
(assert (and (= "" (qs :input)) (not (qs :locked)) (= "q2" (get-in qs [:question :id]))))
(assert (nil? (tui-key qs :enter)) "Enter alone does not carry the earlier yes")
(tui-key qs "no")
(assert (deep= [:submit "no"] (tui-key qs :enter)))

# Layout: transcript above, status line, input below; every row fits the width.
(def st (tui-state {:session "work" :provider "openai" :model "gpt-5"}))
(put st :size [30 12])
(tui-add st :user "what is the answer to everything?")
(tui-message st {:type "thinking" :delta "Let me "})
(tui-message st {:type "thinking" :delta "think."})
(tui-message st {:type "text" :delta "The answer "})
(tui-message st {:type "text" :delta "is 42."})
(tui-message st {:type "tool" :name "eval"})
(assert (string/find "▸ eval …" (screen st)) "a running tool")
(tui-message st {:type "tool-result" :name "eval" :text "42\nsecond\nthird" :error false})
(tui-message st {:type "done" :status "complete" :usage {:input 10 :output 5 :cache-read 2 :cache-write 1}})
(def rows (texts st))
(assert (= 12 (length rows)))
(each row rows (assert (<= (tui-width row) 30) row))
(assert (= "› what is the answer to" (rows 0)) (rows 0))
(assert (= "  everything?" (rows 1)))
(assert (= ["\e[2;3m" "Let me think."] (((tui-render st) :lines) 2)) "thinking is dimmed and joined")
(assert (= "The answer is 42." (rows 4)))
(assert (= "▸ eval ✓ 42  (+2 lines)" (rows 5)) "tool results are collapsed")
(assert (= " prime │ work │ idle │ openai…" (rows 10)) (rows 10))
(tui-message st {:type "done" :status "complete" :usage {:input 1 :output 1 :cache-read 0 :cache-write 0}})
(put st :size [120 12])
(assert (string/find "tokens in 11 out 6 cache 2/1" ((texts st) 10)) "usage accumulates")
(assert (= "› " ((texts st) 11)))
(tui-message st {:type "done" :status "aborted" :usage nil})
(assert (string/find "[cancelled]" (screen st)))
(tui-message st {:type "tool-result" :name "eval" :text "boom" :error true})
(assert (string/find "▸ eval ✗ boom" (screen st)))
# The transcript keeps its newest lines in view and scrolls with Page Up/Down.
(put st :size [30 6])
(for k 0 20 (tui-add st :info (string "line " k)))
(assert (= "line 19" ((texts st) 3)))
(tui-key st :page-up)
(assert (string/find "↑" ((texts st) 4)))
(assert (not= "line 19" ((texts st) 3)))
(tui-key st :page-down)
(assert (= "line 19" ((texts st) 3)))

# Input decoding.
(assert (deep= [@["ab" :up "cd" :enter :ctrl-c :newline :newline] ""] (tui-keys "" "ab\e[Acd\r\x03\n\e\r")))
(assert (deep= [@["x\ny\\u009b"] ""] (tui-keys "" "\e[200~x\r\ny\u009b\e[201~")) "pastes are text")
(assert (deep= [@["a"] "\xc3"] (tui-keys "" "a\xc3")) "a split UTF-8 sequence waits")
(assert (deep= [@["é"] ""] (tui-keys "\xc3" "\xa9")))
(assert (deep= [@[] "\e[20"] (tui-keys "" "\e[20")) "a split escape sequence waits")
(assert (deep= [@[:delete :page-up :home :end :escape] ""] (tui-keys "" "\e[3~\e[5~\eOH\e[F\e")))
(assert (deep= [@["ok"] ""] (tui-keys "" "\e[1;5Pok")) "unknown sequences are dropped")

# Editing, multi-line input and history.
(def ed (tui-state {:session "s" :provider "p" :model "m"}))
(put ed :size [20 12])
(each k ["héllo" :left :left :backspace] (tui-key ed k))
(assert (= "hélo" (ed :input)))
(assert (= 3 (ed :cursor)) "the cursor moves by character, not byte")
(each k [:home "> " :end :newline "second line" :up] (tui-key ed k))
(assert (= "> hélo\nsecond line" (ed :input)))
(assert (= 7 (ed :cursor)) "up keeps the column on the previous line")
(def r (tui-render ed))
(assert (= "› > hélo" (((r :lines) 10) 1)))
(assert (= "  second line" (((r :lines) 11) 1)))
(assert (deep= [10 8] (r :cursor)))
(each k [:down :end :kill-word] (tui-key ed k))
(assert (= "> hélo\nsecond " (ed :input)))
(tui-key ed :kill-start)
(assert (= "> hélo\n" (ed :input)))
(assert (deep= [:submit "> hélo"] (tui-key ed :enter)))
(assert (= "" (ed :input)))
(each k ["two" :enter "three" :enter "draft" :up] (tui-key ed k))
(assert (= "three" (ed :input)))
(tui-key ed :up)
(assert (= "two" (ed :input)))
(tui-key ed :down)
(tui-key ed :down)
(assert (= "draft" (ed :input)) "the draft returns below the history")
(assert (nil? (tui-key ed :ctrl-c)))
(assert (= "" (ed :input)) "Ctrl-C clears the input first")
(assert (deep= [:exit] (tui-key ed :ctrl-c)) "and exits when idle with no input")
(assert (deep= [:exit] (tui-key ed :ctrl-d)))
(assert (deep= [:switch "other"] (do (each k ["/session other"] (tui-key ed k)) (tui-key ed :enter))))
(each k ["/session ../x"] (tui-key ed k))
(assert (nil? (tui-key ed :enter)))
(assert (string/find "/session NAME" (screen ed)))
# A long input scrolls to keep the cursor in view.
(put ed :size [12 9])
(tui-key ed (string/repeat "word " 20))
(def long (tui-render ed))
(assert (= 9 (length (long :lines))))
(assert (deep= [8 2] (long :cursor)) "the input takes at most a third of the screen, cursor in view")
# The session list.
(put ed :picker @{:items @["alpha" "other" "s"] :index 2})
(assert (string/find "* s" (screen ed)))
(tui-key ed :up)
(assert (deep= [:switch "other"] (tui-key ed :enter)))
(assert (nil? (ed :picker)))
# Session names in the list are escaped like everything else on screen.
(put ed :picker @{:items @["evil\e]52;c;eA==\a\e[2J"] :index 0})
(assert (not (string/find "\e]52" (string (tui-frame (tui-render ed))))) "session names cannot inject escapes")
(put ed :picker nil)

# End to end: `prime-odin tui` with its in-process daemon, against the fixture server.
(def port (or (os/getenv "PRIME_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def data (string (or (os/getenv "TMPDIR") "/tmp") "/prime-tui-" (os/time) "-"
                  (math/floor (* 1e9 (math/random)))))
(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/stat p) (os/rm p)))
(def child-env {"PRIME_ROOT" (os/cwd) "PRIME_DATA" data "PRIME_TEST_KEY" "test-secret"
                "PRIME_CREDENTIAL_BINDINGS" (string "PRIME_TEST_KEY=" origin)
                "HOME" data "COLUMNS" "100" "LINES" "30" "PATH" (os/getenv "PATH")})

# Reads proc's stdout into out until it contains marker (or the stream ends).
(defn read-until [proc out marker &opt seconds]
  (def done (ev/chan))
  (ev/go (fn []
           (try (ev/with-deadline (or seconds 30)
                  (while (and (not (string/find marker out)) (:read (proc :out) 4096 out))))
             ([_] nil))
           (ev/give done true)))
  (ev/take done)
  (string/find marker out))

(def server (os/spawn [(os/getenv "PRIME_ODIN") "agent/json.janet" "tests/http-server.janet"] :p))
(defer (do (os/proc-kill server) (os/proc-wait server) (remove-tree data))
  (var ready false)
  (for attempt 0 200
    (unless ready
      (set ready (= 200 ((http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)))
      (unless ready (os/sleep 0.025))))
  (assert ready "fixture server did not start")
  (os/mkdir data)
  (spit (string data "/providers.jdn")
        (string/format "%j" [{:id :script :protocol :openai-chat :endpoint (string origin "/script")
                              :credential "PRIME_TEST_KEY"}
                             {:id :drip :protocol :openai-chat :endpoint (string origin "/drip")
                              :credential "PRIME_TEST_KEY"}]))

  # Headless (no terminal): the same loop reads keys from stdin and draws to stdout.
  (def headless (os/spawn [(os/getenv "PRIME_ODIN") "tui" "--provider" "script" "--model" "m"]
                          :pe (merge child-env {:in :pipe :out :pipe :err :pipe})))
  (def out @"")
  (:write (headless :in) "RUN:(def x 41)\rRUN:(+ x 1)\r/session other\rhello\r")
  (assert (read-until headless out "echo: hello") out)
  (each expected ["› RUN:(+ x 1)" "▸ eval ✓ 42" "saw: 42" "│ other │"]
    (assert (string/find expected out) (string expected " missing")))
  (:write (headless :in) "\x0f\e[A\r") # the session list: back to default
  (assert (read-until headless out "switched to session default"))
  (def last-frame (last (string/split "\e[?2026h" out)))
  (assert (string/find "│ default │" last-frame) last-frame)
  (assert (string/find "saw: 42" last-frame) "the default session's transcript is kept")
  (:write (headless :in) "\x03")
  (:read (headless :out) :all out)
  (def err (string (:read (headless :err) :all)))
  (assert (= 0 (os/proc-wait headless)) err)
  (assert (= 8 (length ((open-context (string data "/sessions/default.jdn")) :history))))
  (assert (= 2 (length ((open-context (string data "/sessions/other.jdn")) :history))))

  # On a pseudo-terminal: raw keys, live streaming, Ctrl-C cancels the turn, then exits.
  (if-let [script (find |(os/stat (string $ "/script")) (string/split ":" (or (os/getenv "PATH") "")))]
    (let [command (string "exec '" (os/getenv "PRIME_ODIN") "' tui --provider drip --model m --session slow")
          pty (os/spawn [(string script "/script") "-q" "-c" command "/dev/null"]
                        :pe (merge child-env {:in :pipe :out :pipe}))
          screen @""]
      (defer (unless (pty :return-code) (os/proc-kill pty) (os/proc-wait pty))
        (read-until pty screen "│ idle │")
        (assert (string/find "\e[?1049h" screen) "the alternate screen is entered")
        (:write (pty :in) "stream\r")
        (read-until pty screen "│ running")
        # A Ctrl-C landing before the transfer starts is spent; pressing again is safe.
        (var cancelled false)
        (for attempt 0 60
          (unless cancelled
            (:write (pty :in) "\x03")
            (set cancelled (read-until pty screen "[cancelled]" 0.5))))
        (assert cancelled "Ctrl-C cancels the turn")
        (:write (pty :in) "\x03")
        (read-until pty screen "\e[?1049l")
        (assert (string/find "\e[?1049l" screen) "the terminal is restored on exit")
        (assert (= 0 (os/proc-wait pty)))
    # A native crash (SIGSEGV, as a fault raises it) restores the terminal before the
    # process dies of it: the shell after it finds the line discipline cooked again.
    (let [command (string "'" (os/getenv "PRIME_ODIN") "' tui --provider drip --model m --session crash-restore; "
                          "echo; stty -a; echo STTY-DONE")
          pty (os/spawn [(string script "/script") "-q" "-c" command "/dev/null"]
                        :pe (merge child-env {:in :pipe :out :pipe}))
          screen @""]
      (defer (unless (pty :return-code) (os/proc-kill pty) (os/proc-wait pty))
        (read-until pty screen "│ idle │")
        (def pid (find |(string/find "--session\0crash-restore"
                                     (try (string (slurp (string "/proc/" $ "/cmdline"))) ([_] "")))
                       (filter |(peg/match :d+ $) (os/dir "/proc"))))
        (assert pid "the tui process is running")
        (os/execute ["kill" "-SEGV" pid] :p)
        (read-until pty screen "STTY-DONE")
        (def after (string/slice screen (string/find "\e[?1049l" screen)))
        (assert (string/find "\e[?1049l" screen) "the alternate screen is left")
        (assert (peg/find '(* (+ " " "\n") "icanon") after) after)
        (assert (peg/find '(* (+ " " "\n") "echo") after) after)
        (os/proc-wait pty)))))
    (print "tui: no `script` on PATH, pseudo-terminal test skipped"))
  (print "TUI tests passed"))
