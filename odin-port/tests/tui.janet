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
(assert (= "a\\u200eb\\u200f" (tui-sanitize "a\u200eb\u200f")) "bidirectional marks are escaped, as natively")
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
(assert (deep= [:compact "keep x"] (do (each k ["/compact  keep x "] (tui-key ed k)) (tui-key ed :enter))))
(assert (deep= [:compact ""] (do (each k ["/compact"] (tui-key ed k)) (tui-key ed :enter))))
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

# Markdown in model text: headings, lists (hanging indent), fenced code, inline emphasis
# as styled spans over sanitized text (markers removed; nothing raw reaches the terminal).
(def md (tui-state {:session "s" :provider "p" :model "m"}))
(put md :size [30 20])
(tui-message md {:type "text" :delta "# Title\nSome **bold** and *it* `x\e[2J`.\n- one\n- a long item that wraps here\n```janet\n(+ 1 2)\n```\n2 * 3 * 4 stays"})
(def md-lines ((tui-render md) :lines))
(def md-texts (map |($ 1) md-lines))
(assert (deep= ["\e[1;4m" "Title"] (md-lines 0)) (string/format "%q" (md-lines 0)))
(assert (= "Some bold and it x^[[2J." (md-texts 1)) (md-texts 1))
(assert (deep= @[[5 9 "\e[1m"] [14 16 "\e[3m"] [17 23 "\e[32m"]] ((md-lines 1) 2)) (string/format "%q" (md-lines 1)))
(assert (= "• one" (md-texts 2)))
(assert (= "• a long item that wraps here" (md-texts 3)))
(put md :size [20 20])
(def md-narrow (texts md))
(assert (and (= "• a long item that" (md-narrow 4)) (= "  wraps here" (md-narrow 5))) (string/format "%q" md-narrow))
(assert (deep= ["\e[32m" "(+ 1 2)"] (((tui-render md) :lines) 7)))
(assert (= "2 * 3 * 4 stays" (md-narrow 9)) "a lone star is not emphasis")
(def md-frame (string (tui-frame (tui-render md))))
(assert (string/find "Some \e[1mbold\e[0m and \e[3mit\e[0m" md-frame))
(assert (not (string/find "\e[2J" md-frame)))

# Tool cards: collapsed to their first line; Ctrl-T expands every card to its full result.
(def cards (tui-state {:session "s" :provider "p" :model "m"}))
(put cards :size [40 20])
(tui-message cards {:type "tool" :name "eval"})
(tui-message cards {:type "tool-result" :name "eval" :text "42\nsecond\n\e[31mthird" :error false})
(assert (= "▸ eval ✓ 42  (+2 lines)" ((texts cards) 0)))
(assert (not (string/find "second" (screen cards))))
(assert (deep= [@[:toggle-tools] ""] (tui-keys "" "\x14")))
(tui-key cards :toggle-tools)
(assert (deep= @["  │ 42" "  │ second" "  │ ^[[31mthird"] (array/slice (texts cards) 1 4)) (screen cards))
(tui-key cards :toggle-tools)
(assert (not (string/find "second" (screen cards))) "and collapses them again")

# The earlier transcript of a reopened session goes before what this client shows.
(def reopened (tui-state {:session "s" :provider "p" :model "m"}))
(put reopened :size [60 20])
(tui-add reopened :info "welcome")
(tui-history reopened {:type "history" :total 7 :entries [{:kind "user" :text "hi"} {:kind "tool" :name "eval" :text "1\n2"}
                                                          {:kind "text" :text "**done**"}]})
(assert (deep= @["[earlier history: the last 3 of 7 entries]" "" "› hi" "▸ eval ✓ 1  (+1 lines)" "" "done" "[end of earlier history]" "welcome"]
               (array/slice (texts reopened) 0 8)) (screen reopened))

# Eleventh review: the transcript keeps the newest tui-max-entries entries, so pings (or any
# long session) cannot grow it without bound.
(def flooded (tui-state {:session "s" :provider "p" :model "m"}))
(for i 0 (+ 100 tui-max-entries) (tui-message flooded {:type "notify" :message (string "ping " i) :level "info"}))
(assert (= tui-max-entries (length (flooded :entries))))
(assert (= (string "[info] ping " (+ 99 tui-max-entries)) (string ((last (flooded :entries)) :text))))
(assert (= "[info] ping 100" (string ((first (flooded :entries)) :text))) "the oldest go first")

# A form question in the TUI: one question at a time, Enter alone takes the recommendation,
# Esc declines, an answer that does not fit is shown and asked again.
(def form-q {:type "question" :id "q9" :kind "ask" :text "Which?" :context "Pick *one*"
             :items [{:key "a" :text "Which?" :kind "single" :choices [{:value "x"} {:value "y" :label "Why"}] :default ["x"]}
                     {:key "b" :text "Sure?" :kind "yes_no"}]})
(def fs (tui-state {:session "s" :provider "p" :model "m"}))
(tui-message fs form-q)
(assert (and (string/find "(1/2)" (screen fs)) (string/find "2) Why" (screen fs)) (string/find "recommended: x" (screen fs))))
(assert (deep= [:submit ""] (tui-key fs :enter)) "Enter alone takes the recommendation of an ask")
(assert (nil? (tui-answer fs "")))
(assert (string/find "(2/2)" (screen fs)))
(assert (nil? (tui-answer fs "perhaps")))
(assert (string/find "answer yes or no" (screen fs)))
(def form-answer (tui-answer fs "y"))
(assert (and (= "q9" (form-answer :id)) (= "x" (first (form-answer :answer))) (deep= @[@["yes"]] (form-answer :more))
             (empty? (form-answer :notes))) (string/format "%q" form-answer))
(def fs2 (tui-state {:session "s" :provider "p" :model "m"}))
(tui-message fs2 form-q)
(assert (deep= [:decline] (tui-key fs2 :escape)))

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
(def child-env {"PRIME_ROOT" (os/cwd) "PRIME_DATA" data "PRIME_TEST_KEY" "test-secret" "PI_OFFLINE" "1"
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
  # /compact [instructions]: a compact request; this short session has nothing to summarize.
  (:write (headless :in) "/compact keep x\r")
  (assert (read-until headless out "Session is too short to compact") out)
  (:write (headless :in) "\x03")
  (:read (headless :out) :all out)
  (def err (string (:read (headless :err) :all)))
  (assert (= 0 (os/proc-wait headless)) err)
  (assert (= 8 (length ((open-context (string data "/sessions/default.jdn")) :history))))
  (assert (= 2 (length ((open-context (string data "/sessions/other.jdn")) :history))))

  # Reopened in process: the durable session's earlier transcript is shown, and a cell's
  # question is answered in the TUI (the in-process daemon asks it, not the terminal).
  (def again (os/spawn [(os/getenv "PRIME_ODIN") "tui" "--provider" "script" "--model" "m"]
                       :pe (merge child-env {:in :pipe :out :pipe :err :pipe})))
  (def again-out @"")
  (assert (read-until again again-out "[end of earlier history]") again-out)
  (each expected ["[earlier history]" "› RUN:(+ x 1)" "▸ eval ✓ 42" "saw: 42"]
    (assert (string/find expected again-out) (string expected " missing")))
  (:write (again :in) "RUN:(let [r (ask \"Pick?\" :choices [\"a\" (choice \"b\" \"Bee\")])] (string (r :status) \"/\" (r :answer)))\r")
  (assert (read-until again again-out "2) Bee") again-out)
  (:write (again :in) "2\r")
  (assert (read-until again again-out "saw: answered/b") again-out)
  (:write (again :in) "\x03")
  (:read (again :out) :all again-out)
  (assert (= 0 (os/proc-wait again)) (string (:read (again :err) :all)))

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
    # `run` asks a cell's form on its terminal through its in-process daemon's line client,
    # question by question; a line that does not fit is asked again, agent text is escaped.
    (let [cell `RUN:(let [r (ask [(question :db "Store\e[2J?" :choices ["sqlite" (choice "pg" "Postgres")] :recommended "sqlite")
                                  (question :keep "Keep?" :kind :deck :cards ["a" "b"])
                                  (question :go "Go?" :kind :yes-no)] :context "Setup")]
                      (string/format "%s|%s|%j|%j|%j" (r :status) (get-in r [:answers :db]) (get-in r [:answers :keep]) (get-in r [:answers :go])
                                     (map |[($ :choice) ($ :note)] (r :notes))))`
          command (string "exec '" (os/getenv "PRIME_ODIN") "' run --provider script --model m --session asked '"
                          (string/replace-all "'" "'\\''" cell) "'")
          pty (os/spawn [(string script "/script") "-q" "-c" command "/dev/null"]
                        :pe (merge child-env {:in :pipe :out :pipe}))
          screen @""]
      (defer (unless (pty :return-code) (os/proc-kill pty) (os/proc-wait pty))
        (assert (read-until pty screen "Answer, a number") screen)
        (assert (and (string/find "  | Setup" screen) (string/find "2) Postgres" screen) (string/find "(recommended: sqlite)" screen)) screen)
        (assert (and (string/find "  | Store^[[2J?" screen) (not (string/find "\e[2J" screen))) "the agent's text is escaped")
        (:write (pty :in) "2 # managed\n")
        (assert (read-until pty screen "card 2: b") screen)
        (:write (pty :in) "y\n")
        (assert (read-until pty screen "for each of the 2 cards") screen)
        (:write (pty :in) "y s\n")
        (assert (read-until pty screen "Answer, yes or no") screen)
        (:write (pty :in) "no\n")
        (assert (read-until pty screen `saw: answered|pg|@[true :skip]|false|@[("pg" "managed")]`) screen)
        (os/proc-wait pty)))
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
