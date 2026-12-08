# Task lanes: one ordered queue of work per session, kept in the store.
#
# A task is {:id :session :kind :text :status} with kind "prompt",
# "follow-up" or "steer" and status "queued" "running" "done" "failed"
# "aborted". A lane runs one task at a time through its runner; a steer goes
# to the front of the queue. `abort` cancels the running task and parks the
# lane (nothing more starts until `resume`). Every status change is a put
# under task/<id>, so after a restart `pending` finds the work a dead daemon
# left: a task it was running is run again once, then settled as failed.

(import ../log :as log)
(import ../types :as types)

(defn make-lane
  ```A lane for session `sid`. `runner` is (fn [task] result-data); `on-change`
  is called with each task as its status changes.```
  [store sid runner &opt on-change]
  (def lane @{:store store :sid sid :runner runner :queue @[] :running nil :parked false
              :on-change (or on-change (fn [_] nil)) :wake (ev/chan 1)})
  lane)

(defn- save [lane task]
  (log/put-key (lane :store) (string "task/" (task :id)) task)
  ((lane :on-change) task)
  task)

(defn- set-status [lane task status &opt extra]
  (save lane (merge task {:status status :at (os/time)} (or extra {}))))

(defn- poke [lane] (unless (ev/full (lane :wake)) (ev/give (lane :wake) true)))

(defn submit
  "Queue work; returns the task. A steer goes ahead of everything queued."
  [lane kind text &named id attempts]
  (unless (index-of kind ["prompt" "follow-up" "steer"]) (errorf "lane: unknown task kind %v" kind))
  (def task (save lane {:id (or id (types/new-id "task")) :session (lane :sid) :kind kind :text text
                        :status "queued" :attempts (or attempts 0) :at (os/time)}))
  (if (= kind "steer") (array/insert (lane :queue) 0 task) (array/push (lane :queue) task))
  (poke lane)
  task)

(defn abort
  "Stop the running task and park the lane. Returns the aborted task or nil."
  [lane]
  (put lane :parked true)
  (when-let [[task f done] (lane :running)]
    (ev/cancel f "aborted")
    (unless (ev/full done) (ev/give done [:aborted]))
    task))

(defn resume "Unpark a lane." [lane]
  (put lane :parked false)
  (poke lane))

(defn withdraw
  "Remove a queued task by id; returns it or nil."
  [lane id]
  (when-let [i (find-index |(= ($ :id) id) (lane :queue))]
    (def t ((lane :queue) i))
    (array/remove (lane :queue) i)
    (set-status lane t "aborted")))

(defn start
  "Run the lane's tasks in order on a background fiber. Returns the fiber."
  [lane]
  (put lane :fiber
       (ev/go (fn []
                (forever
                  (while (or (lane :parked) (empty? (lane :queue))) (ev/take (lane :wake)))
                  (def task (set-status lane (first (lane :queue)) "running"
                                        {:attempts (inc (get (first (lane :queue)) :attempts 0))}))
                  (array/remove (lane :queue) 0)
                  (def done (ev/chan 1))
                  (def f (ev/go (fn []
                                  (def r (try [:ok ((lane :runner) task)] ([err] [:error err])))
                                  (unless (ev/full done) (ev/give done r)))
                                nil (ev/chan 1)))
                  (put lane :running [task f done])
                  (def outcome (ev/take done))
                  (put lane :running nil)
                  (match outcome
                    [:ok r] (set-status lane task "done" {:result r})
                    [:error e] (set-status lane task "failed" {:error (string e)})
                    [:aborted] (set-status lane task "aborted"))))
              nil (ev/chan 1))))

(defn pending
  ```Tasks of session `sid` a previous daemon left queued or running, oldest
  first. A running one is offered again once (attempts < 2), else settled
  as failed.```
  [store sid]
  (def out @[])
  (each k (log/keys-with-prefix store "task/")
    (def t (log/get-key store k))
    (when (= (t :session) sid)
      (case (t :status)
        "queued" (array/push out t)
        "running" (if (< (get t :attempts 0) 2)
                    (array/push out t)
                    (log/put-key store k (merge t {:status "failed" :error "interrupted twice by a daemon restart"})))
        nil)))
  (sort-by |($ :at) out))

(defn stop
  "Abort the running task and end the lane's fiber."
  [lane]
  (abort lane)
  (when-let [f (lane :fiber)] (when (fiber/can-resume? f) (ev/cancel f "lane stopped"))))
