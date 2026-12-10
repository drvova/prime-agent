# The TUI in a real terminal: tmux runs `prime-agent`, the test types into
# it and reads the screen, waiting for what it expects to appear. Each test
# runs its own tmux server (its own -S socket) on a fresh agent dir, so
# another run's server (a parallel suite, its namespace ending) never takes
# a test's session with it.
(use ./harness)
(import ../src/std/json :as json)
(import ../src/std/http :as http)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-tmux-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def null (file/open "/dev/null" :w))
(def janet-bin (or (dyn *executable*) "janet"))
# The TUI's runs clear the harness's PI_OFFLINE (it would force telemetry
# off), so each agent dir names this loopback catalog, which serves none:
# the daemon's live catalog never reaches the published one and serves the
# compiled models.
(def catalog-server (http/serve "127.0.0.1" 0 (fn [_] {:status 404 :body "no catalog"})))
(def catalog-url (string "http://127.0.0.1:" (in (net/localname catalog-server) 1) "/catalog.v1.json"))

(defn launch
  ```Start the TUI under a tmux server of its own, in a fresh agent dir
  `<tmp>/<name>`, on the faux model with `script` (its turns), extra
  environment `env` ("K=V" strings) and a `cols` x `rows` terminal.
  Returns {:dir :tmux :screen :wait-for :wait-gone :alive? :stop}.```
  [name script &named env cols rows]
  (def base (string tmp "/" name))
  (os/mkdir base)
  (def dir (string base "/agent"))
  (os/mkdir dir)
  (spit (string dir "/settings.json") (json/encode {:catalogUrl catalog-url}))
  (def socket (string base "/tmux.sock"))
  (def session "pa")
  (def script-path (string base "/script.json"))
  (spit script-path (json/encode script))
  (defn tmux [& args]
    (def p (os/spawn ["tmux" "-S" socket ;args] :p {:out :pipe :err :pipe}))
    (def out (ev/read (p :out) :all))
    (os/proc-wait p)
    (string (or out "")))
  (defn screen [] (tmux "capture-pane" "-p" "-t" session))
  (defn wait-for [text]
    (var s (screen))
    (def deadline (+ (os/clock :monotonic) 20))
    (while (and (not (string/find text s)) (< (os/clock :monotonic) deadline))
      (ev/sleep 0.05)
      (set s (screen)))
    s)
  (defn wait-gone [text]
    (var s (screen))
    (def deadline (+ (os/clock :monotonic) 20))
    (while (and (string/find text s) (< (os/clock :monotonic) deadline))
      (ev/sleep 0.05)
      (set s (screen)))
    s)
  (defn alive? [] (= 0 (os/execute ["tmux" "-S" socket "has-session" "-t" session] :p {:out null :err null})))
  (tmux "new-session" "-d" "-s" session "-x" (string (or cols 120)) "-y" (string (or rows 40))
        (string "env PRIME_AGENT_DIR=" dir " PRIME_AGENT_TELEMETRY=1 PI_OFFLINE= " (string/join (or env []) " ") " "
                janet-bin " " (os/cwd) "/bin/prime-agent --model faux --script " script-path))
  {:dir dir :tmux tmux :screen screen :wait-for wait-for :wait-gone wait-gone :alive? alive?
   :stop (fn []
           (when (alive?) (tmux "kill-server"))
           (os/execute [janet-bin "bin/prime-agent" "shutdown" "--force"] :pe
                       (merge (os/environ) {"PRIME_AGENT_DIR" dir :out null :err null})))})

(defn type-in "Type into the TUI: tmux send-keys arguments." [t & ks] ((t :tmux) "send-keys" "-t" "pa" ;ks))

(if (not= 0 (os/execute ["sh" "-c" "command -v tmux"] :p {:out null}))
  # Skipped, not failed: tmux is what these tests drive.
  (print "  skip tui-in-tmux: tmux is not installed")
  (do
    (deftest the-tui-sends-prompts-runs-commands-and-quits
      (def t (launch "chat" [{:code "(+ 40 2)"} {:text "answer from faux"}]))
      (defer ((t :stop))
        (is (string/find "Prime Agent" ((t :wait-for) "Prime Agent")))
        (type-in t "hello" "Enter")
        (def s1 ((t :wait-for) "— answered"))
        (is (string/find "answer from faux" s1) s1)
        # The daemon the TUI started is a kept one: its keeper owns the dir.
        (is (os/stat (string (t :dir) "/daemon-keeper.owner")) "the TUI's daemon has no keeper")
        (is (string/find "▸ eval" s1) s1)
        # Raw mode: the typed line appears once, as the chat's prompt row
        # (the editor is empty again after the submit).
        (is (= 1 (length (string/find-all "hello" s1))) s1)
        (is (string/find "› hello" s1) s1)
        # The tray names the model and its effort.
        (is (string/find "faux:off" s1) s1)
        # /usage opens the quotas and spend page over the editor.
        (type-in t "/usage" "Enter")
        (def s2 ((t :wait-for) "Spend · local sessions"))
        (is (string/find "Provider quotas" s2) s2)
        (type-in t "Escape")
        ((t :wait-gone) "Spend · local sessions")
        (type-in t "/nope" "Enter")
        (is (string/find "unknown command /nope" ((t :wait-for) "unknown command")))
        # A space after the slash still names the command it runs; /help
        # opens the commands and keys screen, and Escape closes it.
        (type-in t "/ help" "Enter")
        (is (string/find "/checkpoints" ((t :wait-for) "/checkpoints")))
        (type-in t "Escape")
        (is (not (string/find "Commands and keys" ((t :wait-gone) "Commands and keys"))))
        (type-in t "/quit" "Enter")
        (def deadline (+ (os/clock :monotonic) 10))
        (while (and ((t :alive?)) (< (os/clock :monotonic) deadline)) (ev/sleep 0.05))
        (is (not ((t :alive?))) "the TUI did not exit on /quit")
        # Its exit delivered its events to the local mirror: the commands it
        # ran by name (never their arguments or an unknown one), then its exit.
        (def tracked (seq [line :in (string/split "\n" (slurp (string (t :dir) "/telemetry.jsonl")))
                           :when (not (empty? line)) :let [e (json/decode line)]
                           :when (index-of (e :name) ["agent command used" "tui exit"])]
                       [(e :name) (get-in e [:properties :command_name] (get-in e [:properties :exit_reason]))]))
        (is= @[["agent command used" "usage"] ["agent command used" "help"] ["agent command used" "quit"]
               ["tui exit" "session_request"]]
             tracked)))

    (deftest the-editor-takes-lines-completions-and-the-external-editor
      (def editor-script (string tmp "/editor.sh"))
      (spit editor-script "#!/bin/sh\nprintf 'written in the editor\\n' > \"$1\"\n")
      (os/chmod editor-script 8r755)
      (def t (launch "editor" [{:text "noted"}] :env [(string "EDITOR=" editor-script)]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        # Ctrl+J starts a second line; both show under the prompt.
        (type-in t "line one" "C-j" "line two")
        (def s1 ((t :wait-for) "  line two"))
        (is (string/find "> line one\n  line two" s1) s1)
        (type-in t "C-u" "C-h" "C-u")
        ((t :wait-gone) "line")
        # A slash word lists the commands it starts; Tab takes the first.
        (type-in t "/che")
        (def s2 ((t :wait-for) "workspace checkpoints"))
        (is (string/find "› /checkpoints" s2) s2)
        (type-in t "Tab")
        (is (string/find "> /checkpoints" ((t :wait-for) "> /checkpoints")))
        (type-in t "C-u")
        # Ctrl+G hands the draft to $EDITOR and takes the saved text back.
        (type-in t "draft" "C-g")
        (def s3 ((t :wait-for) "> written in the editor"))
        (is (string/find "> written in the editor" s3) s3)
        (type-in t "Enter")
        (is (string/find "noted" ((t :wait-for) "— answered")))))

    (deftest the-chat-scrolls-back-and-follows-again
      (def long-answer (string/join (map |(string "row " $) (range 1 81)) "\n\n"))
      (def t (launch "scroll" [{:text long-answer}] :rows 30))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "go" "Enter")
        (def s1 ((t :wait-for) "— answered"))
        (is (not (string/find "row 1\n" s1)) s1)
        (type-in t "PageUp")
        (def s2 ((t :wait-for) "to follow"))
        (is (string/find "scrolled back" s2) s2)
        (type-in t "M-S-Up")
        (def s3 ((t :wait-for) "Prime Agent"))
        (is (string/find "row 1\n" s3) s3)
        (type-in t "C-S-Down")
        (def s4 ((t :wait-gone) "to follow"))
        (is (string/find "— answered" s4) s4)))

    (deftest a-resize-repaints-the-frame-at-the-new-size
      (def t (launch "resize" [{:text "sized"}] :cols 100 :rows 30))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "go" "Enter")
        ((t :wait-for) "— answered")
        # The resize pipe's write end outlives any collection: the shrunk
        # terminal is painted again, its tray (cut off by the shrink) back on
        # the last row.
        ((t :tmux) "resize-window" "-t" "pa" "-x" "60" "-y" "16")
        (def s ((t :wait-for) "faux:off"))
        (def rows (string/split "\n" (string/trimr s)))
        (is (= 16 (length rows)) s)
        (is (string/find "faux:off" (last rows)) s)))))

(report)
