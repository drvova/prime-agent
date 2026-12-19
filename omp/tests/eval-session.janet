# Persistent sandboxed eval sessions: state survives across cells, limits reset the session.
(def session (open-eval-session :timeout 5))
(defer (close-eval-session session)
  (assert (deep= {:ok true :value "nil" :output ""} (eval-in-session session "(def learned 41) nil")))
  (assert (deep= {:ok true :value "42" :output "hi\n"} (eval-in-session session "(print \"hi\") (+ learned 1)")))
  (def failed (eval-in-session session "(error \"boom\")"))
  (assert (deep= {:ok false :error "boom" :output ""} failed) (string/format "%j" failed))
  (assert (= "41" ((eval-in-session session "learned") :value)) "an error keeps the session")
  (assert (string/find "forbidden by sandbox" ((eval-in-session session `(slurp "agent/MODULES")`) :error)))
  (assert (string/find "forbidden by sandbox" ((eval-in-session session `(os/getenv "PATH")`) :error)))
  (assert (string/find "unavailable" ((eval-in-session session `(native/http-open {})`) :error)))

  # Forged reply frames are detected: stray channel output ends the session.
  (def forged (eval-in-session session `(file/write stdout "0000 2\n{}") (file/flush stdout) 1`))
  (assert (forged :reset) (string/format "%j" forged))
  (def after (eval-in-session session "(def learned 1) learned"))
  (assert (= "1" (after :value)))
  (assert (after :notice) "the model is told its definitions are gone")

  # Runaway cells hit the wall clock; memory exhaustion ends the worker.
  (put session :timeout 1)
  (def spin (eval-in-session session "(forever)"))
  (assert (and (spin :reset) (string/find "time limit" (spin :error))) (string/format "%j" spin))
  (put session :timeout 20)
  (put session :limits {:memory-mb 64})
  (def hog (eval-in-session session "(def b @\"\") (forever (buffer/push b (string/repeat \"x\" 1000000)))"))
  (assert (and (hog :reset) (string/find "worker ended" (hog :error))) (string/format "%j" hog))
  (assert (= "ok" ((eval-in-session session `"ok"`) :value)) "a fresh session follows")

  # The model-facing eval tool runs on the session.
  (def tools @{})
  (define-tool tools (eval-tool (session-evaluator session)))
  (defn cell [code] (run-tool tools {:id "c" :name "eval" :arguments {:code code}}))
  (assert (= "x\n3" (get-in (cell "(def y 3) (print \"x\") y") [:content 0 :text])))
  (def bad (cell "(error \"no\")"))
  (assert (and (bad :error) (= "no" (get-in bad [:content 0 :text]))))

  # Hosted operations: granted by naming a handler, performed in the host mid-cell.
  (def seen @[])
  (def hosted (open-eval-session :timeout 5
                :handlers {"echo" (fn [args seconds] (array/push seen seconds) (string/join args ","))
                           "boom" (fn [_ _] (error "handler failed"))
                           "big" (fn [_ _] (string/repeat "x" (* 9 1024 1024)))}))
  (assert (= "a,b|kept" ((eval-in-session hosted `(def k "kept") (string (cap/call "echo" "a" "b") "|" k)`) :value)))
  (assert (and (number? (first seen)) (< 0 (first seen) 5)) "handlers learn the cell's remaining time")
  (assert (= "handler failed" ((eval-in-session hosted `(cap/call "boom")`) :error)))
  (assert (= "unknown capability request" ((eval-in-session hosted `(cap/call "other")`) :error)))
  (assert (= "kept" ((eval-in-session hosted `k`) :value)) "a failed handler keeps the session")
  (assert (= "hosted result exceeds the size limit" ((eval-in-session hosted `(cap/call "big")`) :error)))
  (assert (= "kept" ((eval-in-session hosted `k`) :value)) "an oversized result keeps the session")
  (close-eval-session hosted)
  (def plain (open-eval-session :timeout 5))
  (assert (= "unknown capability request" ((eval-in-session plain `(cap/call "echo" "a")`) :error)))
  (close-eval-session plain)
  (assert (fails? |(native/session-open @[] {:hosted ["bash"]})) "native operations cannot be hosted")
  (assert (fails? |(native/session-open @[] {:hosted ["Echo!"]})))

  # A cell runs while its caller waits on the event loop: closing its session meanwhile
  # ends it at once, and a second cell cannot start in a session whose cell runs.
  (def busy (open-eval-session :timeout 5))
  (eval-in-session busy "1")
  (def ended (ev/chan))
  (def closing (os/clock :monotonic))
  (ev/go (fn [] (ev/give ended (eval-in-session busy "(forever)"))))
  (ev/sleep 0)
  (assert (fails? |(native/session-eval (busy :id) "2" 5)) "one cell per session")
  (close-eval-session busy)
  (def outcome (ev/take ended))
  (assert (and (outcome :reset) (< (- (os/clock :monotonic) closing) 3)) (string/format "%q" outcome))

  # Review 4: a waiter cancelled while its cell runs never receives the cell's outcome at a
  # later, unrelated wait; the outcome goes to cleanup and the session starts afresh.
  (def abandoned (open-eval-session :timeout 0.5))
  (eval-in-session abandoned "(def kept 1)")
  (def waited (ev/chan 1))
  (def waiter (ev/go (fn []
                       (try (eval-in-session abandoned "(forever)") ([_] nil))
                       (def from (os/clock :monotonic))
                       (def got (ev/sleep 1.5))
                       (ev/give waited [got (- (os/clock :monotonic) from)]))))
  (ev/sleep 0.1)
  (ev/cancel waiter "stop")
  (def [got slept] (ev/take waited))
  (assert (and (nil? got) (>= slept 1.4)) (string/format "the sleep was cut short by %q after %.2fs" got slept))
  (assert ((eval-in-session abandoned "1") :reset) "the abandoned cell's session was ended")
  (assert (not ((eval-in-session abandoned "kept") :ok)) "and the next cell starts afresh")
  (close-eval-session abandoned)
  (print "Persistent eval session fixtures passed"))
