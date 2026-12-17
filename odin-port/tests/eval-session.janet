# Persistent sandboxed eval sessions: state survives across cells, limits reset the session.
(def session (open-eval-session :timeout 5))
(defer (close-eval-session session)
  (assert (deep= {:ok true :value "nil" :output ""} (eval-cell session "(def learned 41) nil")))
  (assert (deep= {:ok true :value "42" :output "hi\n"} (eval-cell session "(print \"hi\") (+ learned 1)")))
  (def failed (eval-cell session "(error \"boom\")"))
  (assert (deep= {:ok false :error "boom" :output ""} failed) (string/format "%j" failed))
  (assert (= "41" ((eval-cell session "learned") :value)) "an error keeps the session")
  (assert (string/find "forbidden by sandbox" ((eval-cell session `(slurp "agent/MODULES")`) :error)))
  (assert (string/find "forbidden by sandbox" ((eval-cell session `(os/getenv "PATH")`) :error)))
  (assert (string/find "unavailable" ((eval-cell session `(native/http {} (fn [_ _]))`) :error)))

  # Forged reply frames are detected: stray channel output ends the session.
  (def forged (eval-cell session `(file/write stdout "0000 2\n{}") (file/flush stdout) 1`))
  (assert (forged :reset) (string/format "%j" forged))
  (def after (eval-cell session "(def learned 1) learned"))
  (assert (= "1" (after :value)))
  (assert (after :notice) "the model is told its definitions are gone")

  # Runaway cells hit the wall clock; memory exhaustion ends the worker.
  (put session :timeout 1)
  (def spin (eval-cell session "(forever)"))
  (assert (and (spin :reset) (string/find "time limit" (spin :error))) (string/format "%j" spin))
  (put session :timeout 20)
  (put session :limits {:memory-mb 64})
  (def hog (eval-cell session "(def b @\"\") (forever (buffer/push b (string/repeat \"x\" 1000000)))"))
  (assert (and (hog :reset) (string/find "worker ended" (hog :error))) (string/format "%j" hog))
  (assert (= "ok" ((eval-cell session `"ok"`) :value)) "a fresh session follows")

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
                           "boom" (fn [_ _] (error "handler failed"))}))
  (assert (= "a,b|kept" ((eval-cell hosted `(def k "kept") (string (cap/call "echo" "a" "b") "|" k)`) :value)))
  (assert (and (number? (first seen)) (< 0 (first seen) 5)) "handlers learn the cell's remaining time")
  (assert (= "handler failed" ((eval-cell hosted `(cap/call "boom")`) :error)))
  (assert (= "unknown capability request" ((eval-cell hosted `(cap/call "other")`) :error)))
  (assert (= "kept" ((eval-cell hosted `k`) :value)) "a failed handler keeps the session")
  (close-eval-session hosted)
  (def plain (open-eval-session :timeout 5))
  (assert (= "unknown capability request" ((eval-cell plain `(cap/call "echo" "a")`) :error)))
  (close-eval-session plain)
  (assert (fails? |(native/session-open @[] {:hosted ["bash"]})) "native operations cannot be hosted")
  (assert (fails? |(native/session-open @[] {:hosted ["Echo!"]})))
  (print "Persistent eval session fixtures passed"))
