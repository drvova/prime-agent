# Driving the TUI in tmux for the user-level tests: each launch runs its own
# tmux server (its own -S socket) on a fresh agent dir, so another run's
# server never takes a test's session with it. A test types with `type-in`
# and waits for what it expects to appear (never a fixed sleep).
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-tmux-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def- null (file/open "/dev/null" :w))
(def- janet-bin (or (dyn *executable*) "janet"))

(defn tmux-missing?
  "Whether tmux is not installed (the tests that drive it are skipped then)."
  []
  (not= 0 (os/execute ["sh" "-c" "command -v tmux"] :p {:out null})))

(defn launch
  ```Start the TUI under a tmux server of its own, in a fresh agent dir
  `<tmp>/<name>`, on the faux model (or `model`) with `script` (its turns), extra
  environment `env` ("K=V" strings) and a `cols` x `rows` terminal.
  With :job-control the pane is an interactive shell that runs the TUI as
  its job (so Ctrl+Z stops it and `fg` brings it back). `cwd` is the
  directory the TUI starts in (the test's own directory by default).
  Returns {:dir :tmux :screen :wait-for :wait-gone :alive? :stop}.```
  [name script &named env cols rows job-control model cwd]
  (def base (string tmp "/" name))
  (os/mkdir base)
  (def dir (string base "/agent"))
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
  (defn wait-until [pred]
    (var s (screen))
    (def deadline (+ (os/clock :monotonic) 20))
    (while (and (not (pred s)) (< (os/clock :monotonic) deadline))
      (ev/sleep 0.05)
      (set s (screen)))
    s)
  (defn alive? [] (= 0 (os/execute ["tmux" "-S" socket "has-session" "-t" session] :p {:out null :err null})))
  (def command (string "env PRIME_AGENT_DIR=" dir " PRIME_AGENT_TELEMETRY=1 " (string/join (or env []) " ") " "
                       janet-bin " " (os/cwd) "/bin/prime-agent --model " (or model "faux") " --script " script-path))
  (if job-control
    (do (tmux "new-session" "-d" "-s" session "-x" (string (or cols 120)) "-y" (string (or rows 40))
              "env PS1=$ bash --norc --noprofile -i")
      (tmux "send-keys" "-t" session command "Enter"))
    (tmux "new-session" "-d" "-s" session "-x" (string (or cols 120)) "-y" (string (or rows 40))
          ;(if cwd ["-c" cwd] []) command))
  {:dir dir :tmux tmux :screen screen :alive? alive?
   :wait-for (fn [text] (wait-until |(string/find text $)))
   :wait-gone (fn [text] (wait-until |(not (string/find text $))))
   :stop (fn []
           (when (alive?) (tmux "kill-server"))
           (os/execute [janet-bin "bin/prime-agent" "shutdown" "--force"] :pe
                       (merge (os/environ) {"PRIME_AGENT_DIR" dir :out null :err null})))})

(defn type-in "Type into the TUI: tmux send-keys arguments." [t & ks] ((t :tmux) "send-keys" "-t" "pa" ;ks))
