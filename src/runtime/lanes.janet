# Task lanes: one ordered queue of work per session, kept in the store.
#
# A task is {:id :session :kind :text :status :trust :source} with kind
# "prompt", "follow-up", "steer" or "compact" (a compaction the client
# asked for, its focus as :text: it waits behind the running turn and holds
# the lane while it runs; no queue view row shows it) and status "queued"
# "running" "done" "failed" "aborted". A lane runs one task at a time through its runner; a
# steer goes ahead of every queued prompt (behind earlier steers), and a
# running turn takes the steers queued behind it at its next step
# (`take-steers`: only those of its own trust, so an outside event's steer
# never joins an owner's turn; one a step under the :steering-mode
# "one-at-a-time"). `abort` cancels the running task and parks
# the lane (nothing more starts until `resume`). Every status change is a
# put under task/<id>, so after a restart `pending` finds the work a dead
# daemon left: a task it was running is run again once, then settled as
# failed.
#
# Under the :follow-up-mode "all" a follow-up that starts takes every
# follow-up queued behind it of its own trust into its one turn (the task
# the runner gets carries their texts, oldest first, as :texts); the tasks
# it took settle with its outcome. Under "one-at-a-time" (the default) each
# follow-up runs as its own turn. Steers that start a turn of their own (no
# turn was running to take them: after an abort) are delivered together the
# same way, unless the :steering-mode is "one-at-a-time".
#
# `withdraw-all` takes every queued task out (each settles "aborted") and
# returns them in order, for a client to restore as steers. The queue view
# goes idle before a finished task's status says so.
#
# The queue view (`view`) is the lane's waiting tasks as two rows lists,
# "steering" and "followUp"; `edit` changes one row of it, addressed by its
# list, index and the text the client saw there (pa-runtime's queue_edit):
# delete, move by `direction` within its list, or replace its text (and move
# it to the other list). An edit that finds another row there is rejected.

(import ../log :as log)
(import ../types :as types)

(defn make-lane
  ```A lane for session `sid`. `runner` is (fn [task] result-data); `on-change`
  is called with each task as its status changes, `on-queue` with the queue
  view after every change of what waits.```
  [store sid runner &opt on-change on-queue]
  @{:store store :sid sid :runner runner :queue @[] :running nil :parked false
    :on-change (or on-change (fn [_] nil)) :on-queue (or on-queue (fn [_] nil)) :wake (ev/chan 1)
    # Who waits for which task to settle (await-task).
    :waiters @{}})

(def- settled-statuses ["done" "failed" "aborted"])

(defn- save [lane task]
  (log/put-key (lane :store) (string "task/" (task :id)) task)
  ((lane :on-change) task)
  (when (index-of (task :status) settled-statuses)
    (when-let [waiting (get-in lane [:waiters (task :id)])]
      (put (lane :waiters) (task :id) nil)
      (each ch waiting (ev/give ch task))))
  task)

(defn await-task
  ```Wait until task `id` of `lane` settles and return its record, or nil
  when the lane stops first (a stopped lane leaves its running task as it
  was, for a revival).```
  [lane id]
  (def kept (log/get-key (lane :store) (string "task/" id)))
  (cond
    (and kept (index-of (kept :status) settled-statuses)) kept
    (lane :stopped) nil
    (let [ch (ev/chan 1)]
      (unless (get-in lane [:waiters id]) (put (lane :waiters) id @[]))
      (array/push (get-in lane [:waiters id]) ch)
      (ev/take ch))))

(defn- set-status [lane task status &opt extra]
  (save lane (merge task {:status status :at (os/time)} (or extra {}))))

(defn- poke [lane] (unless (ev/full (lane :wake)) (ev/give (lane :wake) true)))

(defn view
  "The queue view: {:steering [text ...] :followUp [text ...] :running bool :parked bool}."
  [lane]
  (def q (lane :queue))
  {:steering (tuple/slice (map |($ :text) (filter |(= ($ :kind) "steer") q)))
   :followUp (tuple/slice (map |($ :text) (filter |(index-of ($ :kind) ["prompt" "follow-up"]) q)))
   :running (truthy? (lane :running)) :parked (lane :parked)})

(defn- queue-changed [lane] ((lane :on-queue) (view lane)))

(defn- place [lane task]
  # A continuation (the daemon's own, of a turn a stop or a death cut off)
  # goes ahead of everything, steers included (behind earlier ones); a
  # steer ahead of every queued prompt.
  (def q (lane :queue))
  (cond
    (task :continuation) (array/insert q (or (find-index |(not ($ :continuation)) q) (length q)) task)
    (= (task :kind) "steer")
    (array/insert q (or (find-index |(not (or ($ :continuation) (= ($ :kind) "steer"))) q) (length q)) task)
    (array/push q task)))

(defn submit
  ```Queue work; returns the task. A steer goes ahead of every queued
  prompt. Options: :id and :attempts (a revived task), :continuation (a
  revived task that continues its saved turn behind the interrupted-turn
  notice, src/revival.janet), :trust (default :owner) and :source (who
  sent it), :images (the prompt's image attachments, {:data :mime}),
  :agent-message ({:from :message}: an agent message another session or
  client sent, which a queue clear bounces to its sender).```
  [lane kind text &named id attempts trust source continuation images agent-message]
  (unless (index-of kind ["prompt" "follow-up" "steer" "compact"]) (errorf "lane: unknown task kind %v" kind))
  (def task (save lane {:id (or id (types/new-id "task")) :session (lane :sid) :kind kind :text text
                        :status "queued" :attempts (or attempts 0) :at (os/time)
                        :trust (or trust :owner) :source source :continuation continuation
                        :images images :agent-message agent-message}))
  (place lane task)
  (queue-changed lane)
  (poke lane)
  task)

(defn admission
  "How a task just submitted to `lane` was admitted: \"parked\", \"steered\" or \"queued\"."
  [lane task]
  (cond
    (lane :parked) "parked"
    (and (= (task :kind) "steer") (lane :running)) "steered"
    "queued"))

(defn take-steers
  ```The texts of the steers queued behind the running task that share its
  trust, taken out of the lane (each settled as done, steered into the
  running turn).```
  [lane]
  (def running (get-in lane [:running 0]))
  (if (nil? running)
    @[]
    (do
      (def matching (filter |(and (= ($ :kind) "steer") (= (keyword ($ :trust)) (keyword (running :trust))))
                            (lane :queue)))
      # The steering mode "one-at-a-time" hands the turn one steer per step.
      (def taken (if (= (lane :steering-mode) "one-at-a-time") (take 1 matching) matching))
      (unless (empty? taken)
        (put lane :queue (filter |(not (index-of $ taken)) (lane :queue)))
        (each t taken (set-status lane t "done" {:result {:steered (running :id)}}))
        (queue-changed lane))
      (map |($ :text) taken))))

(def abort-reason "The error an aborted task's runner is cancelled with." "aborted")

(defn abort
  "Stop the running task and park the lane. Returns the aborted task or nil."
  [lane]
  (put lane :parked true)
  (queue-changed lane)
  (when-let [[task f done] (lane :running)]
    (ev/cancel f abort-reason)
    (unless (ev/full done) (ev/give done [:aborted]))
    task))

(defn resume "Unpark a lane." [lane]
  (put lane :parked false)
  (queue-changed lane)
  (poke lane))

(defn withdraw
  "Remove a queued task by id; returns it or nil."
  [lane id]
  (when-let [i (find-index |(= ($ :id) id) (lane :queue))]
    (def t ((lane :queue) i))
    (array/remove (lane :queue) i)
    (queue-changed lane)
    (set-status lane t "aborted")))

(defn withdraw-all
  ```Take every queued task that satisfies `take?` (every input when nil)
  out of the lane, oldest first; each settles "aborted". Returns them.```
  [lane &opt take?]
  # A queued compaction is no input: it stays.
  (defn taken? [t] (and (not= (t :kind) "compact") (or (nil? take?) (take? t))))
  (def taken (filter taken? (lane :queue)))
  (put lane :queue (filter |(not (taken? $)) (lane :queue)))
  (unless (empty? taken) (queue-changed lane))
  (map |(set-status lane $ "aborted" {:result {:withdrawn true}}) taken))

(defn edit
  ```Apply `change` to row `index` of `list` ("steering" or "followUp") in
  the queue view when that row shows `expected`. `change` is {:action
  "delete"}, {:action "move" :direction n} or {:action "replace" :text t
  :list l} (l optional: the list it moves to). Returns "applied" or
  "rejected"; an applied edit resumes a parked lane.```
  [lane list index expected change]
  (def steer? (case list "steering" true "followUp" false (errorf "queue edit: unknown list %v" list)))
  (def rows (filter |(if steer? (= ($ :kind) "steer") (index-of ($ :kind) ["prompt" "follow-up"])) (lane :queue)))
  (def task (get rows index))
  (if (or (nil? task) (not= (task :text) expected))
    "rejected"
    (do
      (def q (lane :queue))
      (case (change :action)
        "delete" (do (array/remove q (index-of task q)) (set-status lane task "aborted"))
        "move" (let [other (get rows (+ index (or (change :direction) 0)))]
                 (when (and other (not= other task) (>= (+ index (change :direction)) 0))
                   (def i (index-of task q))
                   (def j (index-of other q))
                   (put q i other)
                   (put q j task)))
        "replace" (let [to (get change :list list)
                        kind (case to "steering" "steer" "followUp" (if (= (task :kind) "steer") "follow-up" (task :kind))
                               (errorf "queue edit: unknown list %v" to))
                        new (save lane (merge task {:text (or (change :text) (error "queue edit: replace needs its text"))
                                                    :kind kind}))]
                    (if (= to list)
                      (put q (index-of task q) new)
                      (do (array/remove q (index-of task q)) (place lane new))))
        (errorf "queue edit: unknown action %v" (change :action)))
      (put lane :parked false)
      (queue-changed lane)
      (poke lane)
      "applied")))

(defn start
  "Run the lane's tasks in order on a background fiber. Returns the fiber."
  [lane]
  (put lane :stopped false)
  (put lane :fiber
       (ev/go (fn []
                (forever
                  (while (or (lane :parked) (empty? (lane :queue))) (ev/take (lane :wake)))
                  (def lead (first (lane :queue)))
                  (array/remove (lane :queue) 0)
                  (def joined (if (or (and (= (lead :kind) "follow-up") (= (lane :follow-up-mode) "all"))
                                      (and (= (lead :kind) "steer") (not= (lane :steering-mode) "one-at-a-time")))
                                (filter |(and (= ($ :kind) (lead :kind)) (= (keyword ($ :trust)) (keyword (lead :trust))))
                                        (lane :queue))
                                @[]))
                  (unless (empty? joined)
                    (put lane :queue (filter |(not (index-of $ joined)) (lane :queue))))
                  (each t joined (set-status lane t "running" {:batched (lead :id)}))
                  (def task (set-status lane lead "running"
                                        # Its pickup time (on the transcript's clock) tells a revival how far it got.
                                        (merge {:attempts (inc (get lead :attempts 0))
                                                :pickedUpMs (math/floor (* 1000 (os/clock :realtime)))}
                                               (if (empty? joined) {} {:texts [(lead :text) ;(map |($ :text) joined)]}))))
                  (def done (ev/chan 1))
                  (def f (ev/go (fn []
                                  (def r (try [:ok ((lane :runner) task)] ([err] [:error err])))
                                  (unless (ev/full done) (ev/give done r)))
                                nil (ev/chan 1)))
                  (put lane :running [task f done])
                  (queue-changed lane)
                  (def outcome (ev/take done))
                  (put lane :running nil)
                  # Idle before done: a client waiting on the task reads the view settled.
                  (queue-changed lane)
                  (each t [task ;joined]
                    (match outcome
                      [:ok r] (set-status lane t "done" {:result r})
                      [:error e] (set-status lane t "failed" {:error (string e)})
                      [:aborted] (set-status lane t "aborted")))))
              nil (ev/chan 1))))

(defn pending
  ```Tasks of session `sid` a previous daemon left queued or running, oldest
  first. What becomes of a running one is the revival's to say
  (runtime/revive, src/revival.janet).```
  [store sid]
  (def out @[])
  (each k (log/keys-with-prefix store "task/")
    (def t (log/get-key store k))
    (when (and (= (t :session) sid) (index-of (t :status) ["queued" "running"]))
      (array/push out t)))
  (sort-by |($ :at) out))

(defn stop
  "Abort the running task and end the lane's fiber."
  [lane]
  (abort lane)
  (put lane :stopped true)
  (when-let [f (lane :fiber)] (when (fiber/can-resume? f) (ev/cancel f "lane stopped")))
  (eachp [_ waiting] (lane :waiters) (each ch waiting (ev/give ch nil)))
  (table/clear (lane :waiters)))
