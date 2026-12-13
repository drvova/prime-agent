# The wire's topics: a connection's subscriptions and its publishes.
#
# Ported from pa-runtime's wire server (`wire/mod.rs`), on the Janet
# daemon's own frames (D1): an event frame is
#   {"event": <topic>, "seq": n, "sub": <subscription id>, "data": {...}}
# A subscribe replays its `since` from the store (`"now"`: nothing;
# `{"after": n}`: every matching event above n; `{"tail": n}`: the newest n,
# at most bus/max-tail), then sends exactly one
#   {"event": "backfilled", "sub": id, "through_seq": n}
# then the live events above it: no gap and no duplicate, because the bus
# subscription is taken and the replay's end read in one step, and live
# durable events at or below `through_seq` are skipped. A live-only event
# goes to every matching subscription as it is fanned out and never moves
# the cursor. A connection that falls behind (its bus channel full) catches
# up from the store in order; the live-only events it lost are gone. A
# subscribe with an id in use restarts it. A deliberate stop flushes each
# connection (`drained?`) before its `system/closing`.
#
# A client publishes only on `agent/<id>/input`, as the owner, with its
# hello name as the source: the input queues a task in that session and the
# reply is {:seq :task :admission}.

(import ./bus :as bus)
(import ./runtime :as runtime)

(def client-topic-peg "The topics a client may publish on." (peg/compile ~(* "agent/" (<- (some (if-not "/" 1))) "/input" -1)))

(defn- frame [sub-id ev]
  {:event (ev :topic) :seq (ev :seq) :sub sub-id :data (ev :data)})

(defn unsubscribe
  "End subscription `id` of connection `conn`; returns whether it was there."
  [rt conn id]
  (when-let [s (get-in conn [:subs id])]
    (put (conn :subs) id nil)
    (bus/unsubscribe (rt :bus) (s :bus-sub))
    true))

(defn subscribe
  ```Subscribe connection `conn` to `pattern` from `since`, under `id`
  (default the pattern). Returns {:sub :through_seq}.```
  [rt conn pattern since &opt id]
  (def id (or id pattern))
  (unsubscribe rt conn id)
  # Taken before the replay's end is read, with no yield between: nothing
  # published meanwhile is lost or sent twice.
  (def bs (bus/subscribe (rt :bus) pattern (conn :capacity)))
  (def through (bus/last-seq (rt :bus)))
  (def backlog
    (cond
      (or (nil? since) (= since "now")) @[]
      (get since :after) (bus/replay (rt :bus) pattern (since :after) through)
      (get since :tail) (bus/tail (rt :bus) pattern (since :tail))
      (errorf "subscribe: since must be \"now\", {\"after\": n} or {\"tail\": n}")))
  # :busy while it sends (its backlog, or an event it took), :seen-dropped
  # how many of the bus's drops it caught up on: `drained?` reads both.
  (def s @{:bus-sub bs :cursor through :busy true :seen-dropped 0})
  (put (conn :subs) id s)
  (def send (conn :send))
  (ev/go (fn []
           (each ev backlog (send (frame id ev)))
           (send {:event "backfilled" :sub id :through_seq through})
           (while (def ev (do (put s :busy false) (ev/take (bs :chan))))
             (put s :busy true)
             # Fell behind: what the bus dropped for this connection comes
             # back from the store, in order.
             (when (> (bs :dropped) (s :seen-dropped))
               (put s :seen-dropped (bs :dropped))
               (def upto (bus/last-seq (rt :bus)))
               (each old (bus/replay (rt :bus) pattern (s :cursor) upto) (send (frame id old)))
               (put s :cursor upto))
             (cond
               (zero? (ev :seq)) (send (frame id ev))
               (> (ev :seq) (s :cursor)) (do (put s :cursor (ev :seq)) (send (frame id ev))))))
         nil (ev/chan 1))
  {:sub id :through_seq through})

(defn publish
  ```A client's publish of `data` on `topic` (only agent/<id>/input) as the
  owner, from `source`. The input ({:text :kind}) queues a task in the
  session; returns {:seq :task :admission}.```
  [rt topic data source]
  (def m (peg/match client-topic-peg topic))
  (unless m (errorf "publish: a client publishes only on agent/<id>/input, not %s" topic))
  (def text (get data :text))
  (unless (string? text) (error "publish: an input needs its text"))
  (runtime/submit-input rt (first m) text :kind (get data :kind "prompt") :source source :trust :owner))

(defn drained?
  ```Whether connection `conn` has sent everything its subscriptions heard:
  none is sending, holds an event, or owes a catch-up from the store.```
  [conn]
  (all |(and (not ($ :busy)) (zero? (ev/count (get-in $ [:bus-sub :chan])))
             (= (get-in $ [:bus-sub :dropped]) ($ :seen-dropped)))
       (values (conn :subs))))

(defn close
  "End every subscription of a connection."
  [rt conn]
  (each id (keys (conn :subs)) (unsubscribe rt conn id)))

(def methods
  "The wire's topic methods."
  @{"subscribe" (fn [rt conn p]
                  (subscribe rt conn (or (p :topic) (error "missing parameter topic"))
                             (or (p :since) (when-let [a (p :after)] {:after a}) "now")
                             (p :sub)))
    "unsubscribe" (fn [rt conn p] (truthy? (unsubscribe rt conn (or (p :sub) (p :topic)))))
    "publish" (fn [rt conn p] (publish rt (or (p :topic) (error "missing parameter topic"))
                                       (get p :data {}) (get conn :name "client")))})
