# Untrusted source runs in a sandboxed session worker (session.odin, worker.odin): every
# escape route is refused natively, the reply is framed with a nonce, and the worker's
# limits ({:cpu :memory-mb}, the cell's seconds) end runaway code without affecting the host.
# Generation validation (agent/generations.janet) runs its tests this way, as untrusted cells
# of root-less sessions.
(defn isolated [source &named limits timeout]
  (def session (open-eval-session :timeout (or timeout 10) :limits (or limits {})))
  (put session :untrusted true)
  (defer (close-eval-session session) (eval-cell session source)))

(ev/call (fn []
  (def ok (isolated "(def x 40) (print \"side\") (+ x 2)"))
  (assert (and (ok :ok) (= "42" (ok :value)) (= "side\n" (ok :output))) (string/format "%j" ok))
  # Trusted modules are visible: candidates can use the agent's own vocabulary.
  (assert (= `{"a":1}` ((isolated `(json-encode {:a 1})`) :value)))
  (def failed (isolated "(error \"nope\")"))
  (assert (and (not (failed :ok)) (= "nope" (failed :error))) (string/format "%j" failed))
  (assert (not ((isolated "(+ 1") :ok)))

  (each escape [`(slurp "agent/MODULES")`
                `(spit "/tmp/prime-isolation-escape" "x")`
                `(os/execute ["true"] :p)`
                `(os/spawn ["true"] :p)`
                `(os/getenv "PATH")`
                `(os/setenv "X" "1")`
                `(os/exit 0)`
                `(net/connect "127.0.0.1" "1")`
                `(file/open "/etc/hostname")`
                `(native/http-open {:url "https://example.com"})`
                `(http-stream {:url "https://example.com"} (fn [_ _]))`
                `(native/session-open [] {})`
                `(require "spork")`
                `(ffi/native)`
                # Nothing reaches the user or the files: no root, and the trust gate.
                `(ask "Approve?")`
                `(fs-read "agent/MODULES")`]
    (def reply (isolated escape))
    (assert (not (reply :ok)) (string "escape not refused: " escape)))
  (assert (string/find "refused for an untrusted turn: ask" ((isolated `(ask "Approve?")`) :error)))

  # The reply is a frame with a nonce only native code knows: source writing a
  # reply-shaped line or a guessed frame cannot pose as the reply.
  (def forged `{"ok":true,"value":"forged","output":""}`)
  (def guessed (isolated (string/format `(file/write stdout "00000000000000000000000000000000 %d\n" %j) (file/flush stdout) "real"`
                                        (length forged) forged)))
  (assert (and (not (guessed :ok)) (guessed :reset)) (string/format "%j" guessed))

  # Resource limits end runaway candidates without affecting the host.
  (def started (os/clock :monotonic))
  (def spin (isolated "(forever)" :limits {:cpu 1} :timeout 20))
  (assert (string/find "resource limit" (spin :error)) (string/format "%j" spin))
  (assert (< (- (os/clock :monotonic) started) 15) "the CPU limit ended it")
  (def sleepy (isolated "(forever (os/sleep 0.05))" :timeout 1))
  (assert (string/find "time limit" (sleepy :error)) (string/format "%j" sleepy))
  (def hog (isolated "(def b @\"\") (forever (buffer/push b (string/repeat \"x\" 1000000)))"
                     :limits {:memory-mb 64} :timeout 20))
  (assert (not (hog :ok)) (string/format "%j" hog))
  (assert (not ((isolated `(file/write stdout (string/repeat "x" 2000000))`) :ok)))
  (assert (= "ok" ((isolated `"ok"`) :value)) "host still usable after limits")
  (print "Isolated worker fixtures passed")))

# The worker runs off the event loop: another fiber keeps running while it works.
(ev/call (fn []
  (var ticks 0)
  (var working true)
  (ev/spawn (while working (ev/sleep 0.01) (++ ticks)))
  (assert (= "slow" ((isolated `(os/sleep 0.3) "slow"`) :value)))
  (set working false)
  (assert (> ticks 10) (string "the loop ran while the worker worked: " ticks " ticks"))
  (print "Isolated worker runs off the event loop")))
