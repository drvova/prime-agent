# Learned noise shapes (pa-core `kernel/spill/noise.rs` tests).
(use ./harness)
(import ../src/preview_noise :as noise)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-noise-" (os/time) "-" (math/floor (* 1000 (os/clock)))))
(os/mkdir tmp)

(defn run [build failing]
  (string/format "   Compiling serde v1.0.%d\n[2026-11-20T10:00:%02dZ] started\ntest result: ok. %d passed\n%s"
                 build build build
                 (if failing "thread 'x' panicked at src/lib.rs:3:5:\ntest result: ok. 1 passed\n" "")))

(defn sorted-noise [l family] (sort (keys (noise/noise l family))))

(deftest noise-is-learned-after-three-runs-unless-it-sits-beside-a-failure
  (def l (noise/learned))
  (def after (seq [build :range [0 4]]
               # The third run's panic sits right above a `test result` line.
               (noise/observe l "cargo" (run build (= build 2)))
               (sorted-noise l "cargo")))
  (def banner "Compiling serde v#")
  (def stamp "[#-#-#T#Z] started")
  (is= [@[@[] @[] @[banner stamp] @[banner stamp]] @[]]
       [after (sorted-noise l "pytest")]))

(defn wait-for [pred]
  (def deadline (+ (os/clock :monotonic) 10))
  (while (not (pred))
    (assert (< (os/clock :monotonic) deadline) "timed out")
    (ev/sleep 0.005)))

(deftest the-session-snapshot-is-stable-and-later-sessions-inherit
  (def agent (string tmp "/agent"))
  (def first (noise/load (noise/for-project agent "/work/app")))
  (def promoted (sum (seq [build :range [0 3]] (noise/learn first "cargo" (run build false)))))
  (def beside (noise/load (noise/for-project agent "/work/app")))
  # Folding the same output again counts nothing, whichever session does.
  (def again (noise/learn beside "cargo" (run 2 false)))
  (def path (((noise/for-project agent "/work/app") :project) :path))
  # The background saves land in any order: wait for the one that holds the promotion.
  (wait-for |(let [[ok d] (protect (json/decode (slurp path)))]
               (and ok (>= (get-in d [:families :cargo (keyword "Compiling serde v#") :count] 0) 2.7))))
  # A process that never held the project reads what was saved: its store,
  # copied under another agent dir.
  (def other (string tmp "/other"))
  (def moved (((noise/for-project other "/work/app") :project) :path))
  (os/mkdir other)
  (os/mkdir (string other "/preview-noise"))
  (spit moved (slurp path))
  (def next (noise/load (noise/for-project other "/work/app") 5))
  (is= [3 0 @{} true true]
       [promoted again (noise/snapshot first "cargo")
        (truthy? ((noise/snapshot beside "cargo") "Compiling serde v#"))
        (truthy? ((noise/snapshot next "cargo") "Compiling serde v#"))]))

(deftest a-hanging-store-never-holds-the-session-start
  (def agent (string tmp "/hung"))
  (def learner (noise/for-project agent "/work/app"))
  (def path ((learner :project) :path))
  (os/mkdir agent)
  (os/mkdir (string agent "/preview-noise"))
  # Reading a FIFO blocks until a writer opens it: the store's read is held
  # there until this test opens one.
  (assert (zero? (os/execute ["mkfifo" path] :p)))
  (def started (os/clock :monotonic))
  (noise/load learner)
  (def waited (- (os/clock :monotonic) started))
  (noise/learn learner "cargo" (run 0 false))
  (def at-start [(noise/snapshot learner "cargo") ((learner :project) :read) (< waited 5)])
  # Release the held read: a writer opened and closed ends it at EOF.
  (def w (os/open path :w))
  (:close w)
  (wait-for |((learner :project) :read))
  (is= [@{} false true] at-start)
  (is= :fifo ((os/stat path) :mode)))

(os/execute ["rm" "-rf" tmp] :p)
(report)
