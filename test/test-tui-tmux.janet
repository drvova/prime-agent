# The TUI in a real terminal: tmux runs `prime-agent`, the test types into
# it and reads the screen, waiting for what it expects to appear.
(use ./harness)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-tmux-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def session (string "pa-test-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
(def null (file/open "/dev/null" :w))
(def janet-bin (or (dyn *executable*) "janet"))

# A tmux server of this test's own: another run's server (a parallel suite,
# its namespace ending) never takes this one's session with it.
(def socket (string tmp "/tmux.sock"))

(defn tmux [& args]
  (def p (os/spawn ["tmux" "-S" socket ;args] :p {:out :pipe :err :pipe}))
  (def out (ev/read (p :out) :all))
  (os/proc-wait p)
  (string (or out "")))

(defn screen [] (tmux "capture-pane" "-p" "-t" session))

(defn wait-for
  "Wait (at most 20 s) until the screen shows `text`; returns the screen."
  [text]
  (var s (screen))
  (def deadline (+ (os/clock :monotonic) 20))
  (while (and (not (string/find text s)) (< (os/clock :monotonic) deadline))
    (ev/sleep 0.05)
    (set s (screen)))
  s)

(defn wait-for-gone
  "Wait (at most 20 s) until the screen no longer shows `text`."
  [text]
  (def deadline (+ (os/clock :monotonic) 20))
  (while (and (string/find text (screen)) (< (os/clock :monotonic) deadline))
    (ev/sleep 0.05)))

(defn alive? [] (= 0 (os/execute ["tmux" "-S" socket "has-session" "-t" session] :p {:out null :err null})))

(if (not= 0 (os/execute ["sh" "-c" "command -v tmux"] :p {:out null}))
  # Skipped, not failed: tmux is what this test drives.
  (print "  skip tui-in-tmux: tmux is not installed")
  (deftest the-tui-sends-prompts-runs-commands-and-quits
    (def dir (string tmp "/agent"))
    (def script (string tmp "/script.json"))
    (spit script (json/encode [{:code "(+ 40 2)"} {:text "answer from faux"}]))
    (tmux "new-session" "-d" "-s" session "-x" "120" "-y" "40"
          (string "env PRIME_AGENT_DIR=" dir " PRIME_AGENT_TELEMETRY=1 " janet-bin " " (os/cwd) "/bin/prime-agent"
                  " --model faux --script " script))
    (defer (do (when (alive?) (tmux "kill-server"))
             (os/execute [janet-bin "bin/prime-agent" "shutdown" "--force"] :pe
                         (merge (os/environ) {"PRIME_AGENT_DIR" dir})))
      (is (string/find "Prime Agent" (wait-for "Prime Agent")))
      (tmux "send-keys" "-t" session "hello" "Enter")
      (def s1 (wait-for "— answered"))
      (is (string/find "answer from faux" s1) s1)
      # The daemon the TUI started is a kept one: its keeper owns the dir.
      (is (os/stat (string dir "/daemon-keeper.owner")) "the TUI's daemon has no keeper")
      (is (string/find "▸ eval" s1) s1)
      # Raw mode: the typed line appears once, as the chat's prompt row
      # (the editor is empty again after the submit).
      (is (= 1 (length (string/find-all "hello" s1))) s1)
      (is (string/find "› hello" s1) s1)
      (tmux "send-keys" "-t" session "/usage" "Enter")
      (def s2 (wait-for "0 in, 0 out on faux"))
      (is (string/find "0 in, 0 out on faux" s2) s2)
      (tmux "send-keys" "-t" session "/nope" "Enter")
      (is (string/find "unknown command /nope" (wait-for "unknown command")))
      # A space after the slash still names the command it runs.
      (tmux "send-keys" "-t" session "/ help" "Enter")
      # /help opens the commands and keys screen; Escape closes it.
      (wait-for "/checkpoints")
      (tmux "send-keys" "-t" session "Escape")
      (wait-for-gone "Commands and keys")
      (tmux "send-keys" "-t" session "/quit" "Enter")
      (def deadline (+ (os/clock :monotonic) 10))
      (while (and (alive?) (< (os/clock :monotonic) deadline)) (ev/sleep 0.05))
      (is (not (alive?)) "the TUI did not exit on /quit")
      # Its exit delivered its events to the local mirror: the commands it
      # ran by name (never their arguments or an unknown one), then its exit.
      (def tracked (seq [line :in (string/split "\n" (slurp (string dir "/telemetry.jsonl")))
                         :when (not (empty? line)) :let [e (json/decode line)]
                         :when (index-of (e :name) ["agent command used" "tui exit"])]
                     [(e :name) (get-in e [:properties :command_name] (get-in e [:properties :exit_reason]))]))
      (is= @[["agent command used" "usage"] ["agent command used" "help"] ["agent command used" "quit"]
             ["tui exit" "session_request"]]
           tracked))))

(report)
