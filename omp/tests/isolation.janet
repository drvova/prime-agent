# Untrusted source (a generation's candidate) runs in a fresh sandboxed session worker with no
# capabilities; every escape route is refused natively. The cell suspends the calling fiber
# (it runs on a thread), so the fixtures run in one fiber: a top-level form that waits would
# leave the next form running first.
(ev/call (fn []
  (def ok (isolated-eval "(def x 40) (print \"side\") (+ x 2)"))
  (assert (deep= {:ok true :value "42" :output "side\n"} ok) (string/format "%j" ok))
  (assert (= "hi" ((isolated-eval `(string "h" "i")`) :value)))
  # Trusted modules are visible: candidates can use the agent's own vocabulary.
  (assert (= `{"a":1}` ((isolated-eval `(json-encode {:a 1})`) :value)))
  (def failed (isolated-eval "(error \"nope\")"))
  (assert (deep= {:ok false :error "nope" :output ""} failed) (string/format "%j" failed))
  (assert (not ((isolated-eval "(+ 1") :ok)))

  (defn refused? [source]
    (def reply (isolated-eval source))
    (and (not (reply :ok)) reply))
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
                `(cap/call "lines" "a" "0" "0")`
                `(cap/call "fetch" "https://example.com" "1")`
                `(cap/call "ask" "{}")`
                `(cap/call "todo" "get")`
                `(require "spork")`
                `(ffi/native)`]
    (assert (refused? escape) (string "escape not refused: " escape)))

  # The reply is a frame with a nonce only native code knows, not the last output line:
  # source writing a reply-shaped line (the channel then fails the cell), a guessed frame,
  # or ending the worker after writing one cannot pose as the reply; nor can it rewind
  # stdin to read the nonce.
  (def forged `{"ok":true,"value":"forged","output":""}`)
  (def real (isolated-eval (string/format `(file/write stdout "\n" %j "\n") (file/flush stdout) "real"` forged)))
  (assert (= "cell wrote to the session channel" (real :error)) (string/format "%j" real))
  (def crashed (isolated-eval (string/format `(file/write stdout "\n" %j "\n") (file/flush stdout) (while true)` forged)
                              :limits {:cpu 1 :wall 3}))
  (assert (and (not (crashed :ok)) (not= "forged" (crashed :value))) (string/format "%j" crashed))
  (def guessed (isolated-eval (string/format `(file/write stdout "00000000000000000000000000000000 %d\n" %j) (file/flush stdout) (while true)`
                                             (length forged) forged) :limits {:cpu 1 :wall 3}))
  (assert (not (guessed :ok)) (string/format "%j" guessed))
  (def rewound (isolated-eval `(file/seek stdin :set 0) (string (file/read stdin :all))`))
  (assert (or (not (rewound :ok)) (= "nil" (rewound :value)) (= "" (rewound :value))) (string/format "%j" rewound))

  # Resource limits end runaway candidates without affecting the host: the CPU limit (not
  # the wall clock) ends a spinning one; by default after 5 s of CPU, within 10 s.
  (def spin (isolated-eval "(forever)" :limits {:cpu 1 :wall 5}))
  (assert (= "session worker ended (crash or resource limit)" (spin :error)) (string/format "%j" spin))
  (def started (os/clock :monotonic))
  (def default-spin (isolated-eval "(forever)" :limits {:wall 20}))
  (def took (- (os/clock :monotonic) started))
  (assert (and (= "session worker ended (crash or resource limit)" (default-spin :error)) (< 4 took 9))
          (string/format "%j after %.1f s" default-spin took))
  (def sleepy (isolated-eval "(while true (ev/sleep 1))" :limits {:wall 1}))
  (assert (not (sleepy :ok)))
  (def hog (isolated-eval "(def b @\"\") (forever (buffer/push b (string/repeat \"x\" 1000000)))"
                          :limits {:memory-mb 64 :wall 20}))
  (assert (not (hog :ok)) (string/format "%j" hog))
  (assert (not ((isolated-eval `(file/write stdout (string/repeat "x" 2000000))`) :ok)))
  (assert (= 65536 (length ((isolated-eval `(prin (string/repeat "x" 2000000))`) :output))) "printed output is capped")
  (assert (= "ok" ((isolated-eval `"ok"`) :value)) "host still usable after limits")
  (print "Isolated worker fixtures passed")))

# The worker runs off the event loop: another fiber keeps running while it works.
(ev/call (fn []
  (var ticks 0)
  (var working true)
  (ev/spawn (while working (ev/sleep 0.01) (++ ticks)))
  (assert (= "slow" ((isolated-eval `(os/sleep 0.3) "slow"`) :value)))
  (set working false)
  (assert (> ticks 10) (string "the loop ran while the worker worked: " ticks " ticks"))
  (print "Isolated worker runs off the event loop")))
