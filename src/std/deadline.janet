# Waiting with a time limit. `ev/with-deadline` cancels the root task when
# its time runs out, so two nested ones blame the wrong wait; `within` runs
# the work on a fiber of its own and cancels only that fiber.

(defn within
  ```Run (f) on its own fiber: its value, or :timed-out once `secs` pass first
  (the fiber is then cancelled, so what it holds is released). An error of
  (f) is raised again here.```
  [secs f]
  (def ch (ev/chan 1))
  (def worker (ev/go (fn [] (ev/give ch (protect (f)))) nil (ev/chan 1)))
  (def timer (ev/go (fn [] (ev/sleep secs) (ev/give ch :timed-out)) nil (ev/chan 1)))
  (def r (ev/take ch))
  (if (= r :timed-out)
    (do (ev/cancel worker "timed out") :timed-out)
    (do (ev/cancel timer "done") (if (r 0) (r 1) (error (r 1))))))
