# Refinement runs off the turn's path (pa-core session_engine/refine.rs
# `run_refinement`, `commit_refinement`, `start_auto_refine`).
#
# A pass a cell scheduled with `refine`, and the automatic review with the
# pass it approves (engine/auto_refine), start once their turn has ended, on
# a task of their own: the turn returns, and its lane takes its next task,
# while the refiner plans. The plan is committed at the session's next idle
# boundary: when no turn (and no compaction) is running, so a pass never
# writes rows into the middle of a turn; a turn that started meanwhile is
# waited for. The commit applies the proposal to the harness (refusing
# edits to entries that changed while it planned), then appends the
# `refinement_notice` row (or the failure's) and emits the `:refinement`
# event, which the session's store saves.
#
# The settings' `harnessRefinements` switch is read live (`:refinements-
# enabled` on agent/open-session): off, a pass refuses before it plans, an
# automatic review does not start, and a plan whose switch was turned off
# while it planned is discarded at its commit. A session's close cancels
# its runs; `settle` waits for them.

(import ../ai/providers :as providers)
(import ../ai/models :as models)
(import ../compaction :as compaction)
(import ./cost :as cost)
(import ./auxiliary-model :as auxiliary)
(import ./auto_refine :as auto-refine)
(import ../refinement :as refinement)

(def disabled-error "A pass refused because the switch is off." "Harness refinements are disabled in /settings")
(def discarded-error
  "A plan discarded because the switch went off while it planned."
  "Harness refinements were disabled during planning; the result was discarded")

(defn- enabled? [s]
  (if-let [f (s :refinements-enabled)] (f) true))

(defn busy
  "A turn or compaction of `s` started: commits wait until it ends."
  [s]
  (update s :busy |(inc (or $ 0))))

(defn idle
  "The turn or compaction `busy` announced ended; at the last, waiting commits go ahead."
  [s]
  (update s :busy dec)
  (when (zero? (s :busy))
    (def waiting (get s :idle-waiters @[]))
    (put s :idle-waiters @[])
    (each ch waiting (ev/give ch true))))

(defn- await-idle [s]
  (when (pos? (get s :busy 0))
    (def ch (ev/chan 1))
    (put s :idle-waiters (array/push (get s :idle-waiters @[]) ch))
    (ev/take ch)))

(defn in-flight "How many refinement runs of `s` are planning or committing." [s]
  (length (get s :refine-flights [])))

(defn- commit
  "At the next idle boundary, apply `plan` and append its notice; nil when the session closed meanwhile."
  [s plan baseline]
  (await-idle s)
  (unless (s :closed)
    (unless (enabled? s) (error discarded-error))
    (refinement/apply-proposal (s :harness-store) (plan :proposal) (plan :id) :baseline baseline
                               :rollback-of (plan :rollback-of) :note (s :harness-note))))

(defn- report
  "The run's notice row and `:refinement` event (a result, or the failure `err`)."
  [s ok r]
  (unless (s :closed)
    (await-idle s)
    (array/push (s :messages)
                {:role :user :custom "refinement_notice"
                 :text (if ok
                         (string "[refinement: " (r :id) "]\n\n" (refinement/notice-body r))
                         (string "[refinement failed]\n\n" r))})
    ((s :on-event) (if ok {:type :refinement :result r} {:type :refinement :error (string r)}))))

(defn- fly
  "Run `f` on a task of its own, listed in the session's flights until it ends."
  [s f]
  (def flight @{:done (ev/chan 1)})
  (put s :refine-flights (array/push (get s :refine-flights @[]) flight))
  (put flight :fiber
       (ev/go (fn []
                (defer (do (put s :refine-flights (filter |(not= $ flight) (s :refine-flights)))
                         (ev/give (flight :done) true))
                  (f)))
              nil (ev/chan 1))))

(defn start
  ```At the end of a turn on `target`: start the pass a cell scheduled and the
  automatic review its gates arm, each on its own task. `history` is the
  turn's request view, which a round on the session's model forks.```
  [s target history]
  (def store (s :harness-store))
  (def messages (tuple/slice (s :messages)))
  (var refiner nil)
  (defn refiner-target []
    (or refiner (set refiner ((auxiliary/resolve s "refinement" target) :target))))
  (defn ask [system user max-tokens]
    # A helper call: the turn the user waits on is admitted first.
    (def t (providers/stream-turn (refiner-target) {:system system :max-tokens max-tokens :script (s :script)
                                                    :priority :helper :messages [{:role :user :text user}]}))
    (cost/record (s :meter) (models/cost ((refiner-target) :model) (get t :usage {})))
    {:text (get-in t [:message :text] "") :stop (t :stop)})
  (defn note-round [forked]
    (when-let [f (s :on-fact)] (f "auto_refine.round" {:forked forked})))
  (when-let [req (s :pending-refine)]
    (put s :pending-refine nil)
    (fly s (fn []
             (def [ok r] (protect (do
                                    (unless (enabled? s) (error disabled-error))
                                    (def baseline (refinement/snapshot store))
                                    (def plan (refinement/plan store messages ((refiner-target) :model) ask
                                                               :instructions (req :instructions)
                                                               :rollback (req :rollback)))
                                    (commit s plan baseline))))
             (when (or r (not ok)) (report s ok r)))))
  # The automatic review (engine/auto_refine), when its gates arm one.
  (def now (math/floor (* 1000 (os/clock :realtime))))
  # The switch's settings file is read only for a configured review.
  (when-let [g (and store (s :auto-refine) (enabled? s) (s :auto-refine))
             trigger (auto-refine/due (s :auto-refine-state) g now)]
    (when-let [f (s :on-fact)]
      (f "auto_refine.review" {:trigger trigger :every-turn (and (= trigger :turns) (g :every-turn))}))
    # The round forks the session's own request when its model serves the
    # round and the history leaves room for the refiner's prompt and reply
    # (a reply that ended on a tool call is left out: it has no result).
    (def history (let [tail (last history)]
                   (if (and tail (= (tail :role) :assistant) (not (empty? (or (tail :calls) []))))
                     (slice history 0 -2)
                     history)))
    (def shared (and (g :shared-prefix)
                     (deep= (map |(get-in (refiner-target) [:model $]) [:provider :id :api])
                            (map |(get-in target [:model $]) [:provider :id :api]))
                     (<= (+ (compaction/estimate-tokens history (s :system)) auto-refine/instructions-reserve-tokens
                            refinement/max-output-tokens)
                         (get-in target [:model :context] 0))))
    (defn ask-shared [system user max-tokens]
      (def t (providers/stream-turn target {:system (s :system) :system-prefix-len (s :system-prefix-len)
                                            :thinking (s :thinking-level) :max-tokens max-tokens :script (s :script)
                                            :messages [;history {:role :user :text (auto-refine/shared-prefix-instructions system user)}]}))
      (cost/record (s :meter) (models/cost (target :model) (get t :usage {})))
      {:text (get-in t [:message :text] "") :stop (t :stop)})
    (fly s (fn []
             (def asking (if shared ask-shared ask))
             (def [ok r] (protect (do
                                    (def baseline (refinement/snapshot store))
                                    (def plan (auto-refine/plan (s :auto-refine-state) store messages
                                                                ((refiner-target) :model)
                                                                (fn [& args] (note-round shared) (asking ;args))
                                                                trigger now :forked shared))
                                    (when plan (commit s plan baseline)))))
             (when (or r (not ok)) (report s ok r))))))

(defn settle
  "Wait until every refinement run of `s` has committed or failed."
  [s]
  (while (pos? (in-flight s))
    (ev/take ((first (s :refine-flights)) :done))))

(defn cancel
  "Cancel the refinement runs of `s` (its close)."
  [s reason]
  (each flight (get s :refine-flights [])
    (ev/cancel (flight :fiber) reason)))
