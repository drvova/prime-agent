# The runtime's sub-agent ledger and the agents view's feeds (pa-runtime's
# `subagents/family.rs` and `daemon/handlers/feeds.rs`, pa-core's
# `session_engine::rlm_ledger` and `rlm_roster`).
#
# The ledger: every child a session's family spawns is a row kept in the
# agent store under rlm-ledger/<child id> — {:id :parent :root :name :task
# :spawnCode (the spawning cell's code, its first 4 KiB) :status :result :error :worktree :created :updated} — written at spawn
# and when it settles. A parent opened again (revived or woken) gets the
# children its ledger records as settled children (engine/family's
# seed-children): one a dead or stopped daemon left running is listed as
# "failed" (pa-runtime's family.rs, `a_child_still_running_at_a_restart_is_
# listed_as_failed_after_it`): its turn is not run again, since a Janet
# child's kernel and conversation lived in the process that ended.
#
# Each child also has its display file, display-grade and never topology:
# <agent dir>/session-artifacts/<parent>/<child>/rlm-subagent.json
# ({:type "rlm_subagent" :childId :sessionName :sessionDir :sessionFile
# :prompt :status :createdAt}, mode 0600, replaced whole), "running" from
# its spawn and "completed" once it settles; a reopen leaves the file of a
# child the restart cut off reading "running". A deleted child's row goes
# and its file reads "deleted", which is never written over.
#
# A child's spend is written into its parent's transcript (pa-core's
# rlm_usage): at its spawn the parent's last assistant row is its target
# (rlm-usage/<child id>), and after each of its turns what it spent since
# the last is a `child_usage_attributed` row there, its aggregate the
# target's usage with the child's added (the parent's context size kept).
#
# The feeds are live only and display only: never stored, never in a model's
# context. `runtime/roster` carries a root's rows (its own and its
# descendants') each time one changes, and `runtime.roster {root?}` reads
# them; `runtime/traffic` carries each message between a parent and a child,
# and `runtime.traffic {root}` reads the root's ring (the newest
# traffic-ring entries). A stopped root's row passivates (status
# "inactive").
#
# A background child's settle, and a child's message (not a progress
# report), wake its idle parent for a turn over it (Rust's notice turn), and
# `session.wait_idle {id timeout?}` answers {:session} once the session runs
# and holds nothing, its children have settled (their own sessions idle
# too) and the turn a settle woke it for has run.

(import ../log :as log)
(import ../session :as session)
(import ../catalog :as catalog)
(import ../engine/family :as family)
(import ../agent :as agent)
(import ../types :as types)
(import ./lanes :as lanes)
(import ./entries :as entries)
(import ./bus :as bus)
(import ../std/json :as json)
(import ../usage_scan :as usage-scan)

(def traffic-ring "Traffic entries kept per root." 200)

(defn- row-key [id] (string "rlm-ledger/" id))

(defn display-path
  "Where child `child`'s display file of parent `parent` lives under agent dir `dir`."
  [dir parent child]
  (string dir "/session-artifacts/" parent "/" child "/rlm-subagent.json"))

(defn- write-display
  ```Replace a child's display file with `entry` (atomically, mode 0600),
  unless it reads "deleted".```
  [dir parent child entry]
  (def path (display-path dir parent child))
  (def current (try (json/decode (slurp path)) ([_] nil)))
  (unless (= "deleted" (get current :status))
    (var at dir)
    (each part ["session-artifacts" parent child]
      (set at (string at "/" part))
      (unless (os/stat at) (os/mkdir at)))
    (def tmp-path (string path ".tmp-" (string/join (map |(string/format "%02x" $) (os/cryptorand 4)))))
    (spit tmp-path "")
    (os/chmod tmp-path 8r600)
    (spit tmp-path (string (json/encode-string entry) "\n"))
    (os/rename tmp-path path)))

(defn- deleted-key [id] (string "rlm-deleted/" id))

(defn- usage-sum
  ```The sum of own-usage summaries ({:inputTokens :outputTokens :cost},
  nil for none), nil when every one is nil.```
  [summaries]
  (def present (filter dictionary? summaries))
  (unless (empty? present)
    {:inputTokens (sum (map |(get $ :inputTokens 0) present))
     :outputTokens (sum (map |(get $ :outputTokens 0) present))
     :cost (sum (map |(get $ :cost 0) present))}))

(defn deleted-descendant-usage
  ```The spend of session `id`'s deleted sub-agents and theirs (the agents
  view's and the catalog's rollup term, `deletedDescendantUsage`), or nil.```
  [store id]
  (usage-sum (seq [k :in (log/keys-with-prefix store "rlm-deleted/")
                   :let [r (log/get-key store k)]
                   :when (= id (r :parent))]
               (r :usage))))

(defn ledger-rows
  "The ledger's rows of the children of `parent`, oldest first."
  [store parent]
  (sort-by |($ :created)
           (filter |(= ($ :parent) parent)
                   (map |(log/get-key store $) (log/keys-with-prefix store "rlm-ledger/")))))

(defn- root-of [store id]
  (if-let [r (log/get-key store (row-key id))] (r :root) id))

(defn- descendants [store root]
  (sort-by |($ :created)
           (filter |(= ($ :root) root)
                   (map |(log/get-key store $) (log/keys-with-prefix store "rlm-ledger/")))))

(defn passive-rows
  ```The catalog rows of the sub-agents below the root rows `rows` (the
  saved list's page) and the roots open in `rt`, not open themselves: each
  its session's catalog row with its parent's transcript (:parentSessionPath)
  and its depth (:rlmDepth). Rust's passive ledger walk (rlm_roster).```
  [rt rows]
  (def store (rt :store))
  (def roots (distinct [;(map |($ :id) rows) ;(filter |(nil? (get-in rt [:sessions $ :parent])) (keys (rt :sessions)))]))
  (seq [root :in roots
        r :in (descendants store root)
        :when (and (nil? (get-in rt [:sessions (r :id)])) (session/record store (r :id)))]
    (merge (catalog/info store (r :id))
           {:parentSessionPath (get (session/record store (r :parent)) :locator) :rlmDepth (get r :depth 1)})))

(defn roster
  ```The roster of `root` (every root session the store holds when nil): the
  root's row ({:id :root :status :model}, "active" while open, else
  "inactive") and its descendants' ledger rows.```
  [rt &opt root]
  (def store (rt :store))
  (def roots (if root [root] (map |($ :id) (session/list-sessions store))))
  (mapcat (fn [r]
            (def rec (session/record store r))
            [{:id r :root r :status (if (get-in rt [:sessions r]) "active" "inactive")
              :model (get rec :model)}
             ;(descendants store r)])
          roots))

(defn- publish-roster [rt root]
  (bus/publish (rt :bus) "runtime/roster" {:root root :rows (roster rt root)}))

(defn- idle-lane?
  "Whether `lane` runs nothing and holds nothing queued (a parked lane never is)."
  [lane]
  (and (nil? (lane :running)) (empty? (lane :queue)) (not (lane :parked))))

(defn on-family
  ```The family listener of the runtime's session `id`: keeps the ledger and
  the feeds (engine/family's :on-family).```
  [rt id]
  (fn [kind data]
    (def store (rt :store))
    (def root (root-of store (data :parent)))
    (case kind
      :spawned (let [row {:id (data :id) :parent (data :parent) :root root :name (data :name)
                          :task (data :task) :status "running" :worktree (data :worktree)
                          :depth (data :depth) :model (data :model) :spawnCode (data :spawn-code)
                          :created (os/clock :realtime) :updated (os/clock :realtime)}]
                 (log/put-key store (row-key (data :id)) row)
                 # No assistant row leaves the child without a target: its spend is not attributed.
                 (when-let [target (find |(and (= ($ :role) :assistant) ($ :entry-id))
                                         (reverse (get-in rt [:sessions (data :parent) :session :messages] [])))]
                   (log/put-key store (string "rlm-usage/" (data :id)) {:target (target :entry-id)}))
                 (write-display (rt :dir) (data :parent) (data :id)
                                {:type "rlm_subagent" :childId (data :id) :sessionName (data :name)
                                 :sessionDir (string (rt :dir) "/session-artifacts/" (data :parent) "/" (data :id))
                                 :sessionFile (get (session/record store (data :id)) :locator "")
                                 :prompt (data :task) :status "running"
                                 :createdAt (math/floor (* 1000 (row :created)))}))
      :settled (when-let [r (log/get-key store (row-key (data :id)))]
                 (log/put-key store (row-key (data :id))
                              (merge r {:status (string (data :status)) :result (data :result)
                                        :error (data :error) :updated (os/clock :realtime)}))
                 (when-let [shown (try (json/decode (slurp (display-path (rt :dir) (data :parent) (data :id)))) ([_] nil))]
                   (write-display (rt :dir) (data :parent) (data :id) (merge shown {:status "completed"})))
                 # The continuation the parent's running children held runs
                 # as its next turn once the last of them settled (the
                 # gates it may run never hold the child's settle).
                 # A headless run waits while :owed-submitting is set: the
                 # continuation is taken, and its task queued, under it.
                 # Else a background child's settle wakes its idle parent
                 # for a turn over the notice (Rust's notice turn): no cell
                 # waits on its answer there.
                 (when-let [e (get-in rt [:sessions (data :parent)])]
                   (put (e :session) :owed-submitting true)
                   (ev/go (fn []
                            (def [ok err] (protect (if-let [text (agent/take-owed-continuation (e :session))]
                                                     (lanes/submit (e :lane) "follow-up" text)
                                                     (when (and (data :background) (idle-lane? (e :lane)))
                                                       (lanes/submit (e :lane) "follow-up"
                                                                     (string "[sub-agent " (data :name) " (" (data :id) ") " (data :status) "]\n"
                                                                             (if (= (data :status) :done) (data :result) (data :error))))))))
                            (put (e :session) :owed-submitting nil)
                            (unless ok
                              (types/scope-log (get-in e [:session :scope]) :warn
                                               "owed continuation failed" {:error (string err)})))
                          nil (ev/chan 1))))
      # A deleted child's row goes (its parent opened again does not seed
      # it); its display file reads "deleted" and is never written over.
      # Its spend, with its own deleted descendants', is kept under its
      # parent (`deleted-descendant-usage`): the deleted child keeps no row.
      :deleted (do (when-let [r (log/get-key store (row-key (data :id)))]
                     (when (session/record store (data :id))
                       (log/put-key store (deleted-key (data :id))
                                    {:id (data :id) :parent (data :parent) :root root
                                     :usage (usage-sum [(get (catalog/info store (data :id)) :usage)
                                                        (deleted-descendant-usage store (data :id))])})))
                   (log/delete-key store (row-key (data :id)))
                 (when-let [shown (try (json/decode (slurp (display-path (rt :dir) (data :parent) (data :id)))) ([_] nil))]
                   (write-display (rt :dir) (data :parent) (data :id) (merge shown {:status "deleted"}))))
      # A message (not a progress report) from a child to its idle parent
      # wakes the parent for a turn over it, taken from the inbox
      # agent-receive would read it from.
      :traffic (let [ring (or (get-in rt [:traffic root]) (get-in (put-in rt [:traffic root] @[]) [:traffic root]))
                     entry {:root root :from (data :from) :to (data :to) :text (data :text)
                            :progress (data :progress) :at (os/clock :realtime)}]
                 (array/push ring entry)
                 (when (> (length ring) traffic-ring) (array/remove ring 0))
                 (bus/publish (rt :bus) "runtime/traffic" entry)
                 (when-let [e (and (= (data :to) (data :parent)) (not (data :progress))
                                   (get-in rt [:sessions (data :parent)]))]
                   (def inbox (get-in e [:session :family :inbox]))
                   (when-let [at (and (idle-lane? (e :lane))
                                      (find-index |(and (= ($ :from) (data :from)) (= ($ :text) (data :text))) inbox))]
                     (array/remove inbox at)
                     (lanes/submit (e :lane) "follow-up"
                                   (string "[message from sub-agent " (data :from) "]\n" (data :text)))))))
    (unless (= kind :traffic) (publish-roster rt root))))

(defn attribute-child-usage
  ```Write what sub-agent `cid` spent since its last attribution into its
  open parent's transcript, as a `child_usage_attributed` row with
  `origin` ("spawn_task" for its spawn's run, else "direct_user"). A child
  without a target, or whose parent is not open, owes it to a later turn.```
  [rt cid origin]
  (def store (rt :store))
  (def key (string "rlm-usage/" cid))
  (def kept (log/get-key store key))
  (def parent (get-in rt [:sessions cid :parent]))
  (def ps (get-in rt [:sessions parent :session]))
  (when (and kept ps)
    (def child-scan (usage-scan/scanner))
    (each r (session/transcript-rows store cid) (usage-scan/fold-row child-scan r))
    (def spent ((usage-scan/totals child-scan) :total))
    (def before (get kept :attributed {:cost {}}))
    (def fields [:input :output :cacheRead :cacheWrite :totalTokens])
    (def cost-fields [:input :output :cacheRead :cacheWrite :total])
    (def delta (struct ;(mapcat |[$ (- (spent $) (get before $ 0))] fields)
                       :cost (struct ;(mapcat |[$ (- (get-in spent [:cost $]) (get-in before [:cost $] 0))] cost-fields))))
    (def target-scan (usage-scan/scanner))
    (each r (session/transcript-rows store parent) (usage-scan/fold-row target-scan r))
    (def target (get-in target-scan [:by-id (kept :target)]))
    (when (and target (or (some |(pos? (delta $)) fields) (pos? (get-in delta [:cost :total]))))
      # Child work adds to the billable totals, never to the parent's context size.
      (def context (if (pos? (target :totalTokens)) (target :totalTokens)
                     (+ (target :input) (target :output) (target :cacheRead) (target :cacheWrite))))
      (def aggregate (struct ;(mapcat |[$ (+ (target $) (delta $))] fields)
                             :totalTokens context
                             :cost (struct ;(mapcat |[$ (+ (get-in target [:cost $]) (get-in delta [:cost $]))] cost-fields))))
      (array/push (ps :custom-entries)
                  {:row {:type "child_usage_attributed" :targetId (kept :target) :childUsage delta
                         :aggregateUsage aggregate :origin origin}})
      (session/save-new-messages store ps)
      (log/put-key store key (merge kept {:attributed spent})))))

(defn reopen-children
  ```Seed open session `id`'s family with the children its ledger records;
  a child a dead or stopped daemon left running is listed as "failed".
  Returns the ids of those that have a session of their own to reopen.```
  [rt id]
  (def store (rt :store))
  (def rows (seq [r :in (ledger-rows store id)]
              (if (= (r :status) "running")
                (log/put-key store (row-key (r :id))
                             (merge r {:status "failed" :error "interrupted: the daemon restarted while it ran"
                                       :updated (os/clock :realtime)}))
                r)))
  (family/seed-children (get-in rt [:sessions id :session :family])
                        (map |{:id ($ :id) :name ($ :name) :status ($ :status) :result ($ :result)
                               :error ($ :error) :worktree ($ :worktree)}
                             rows))
  (seq [r :in rows :when (session/record store (r :id))] (r :id)))

(defn session-changed
  "A root session opened or stopped: its roster row changed."
  [rt id]
  (publish-roster rt (root-of (rt :store) id)))

(defn- quiet?
  "Whether open session `id` (and every child below it) runs and owes nothing."
  [rt id]
  (def e (get-in rt [:sessions id]))
  (or (nil? e)
      (and (nil? (get-in e [:lane :running])) (empty? (get-in e [:lane :queue]))
           (not (get-in e [:session :owed-submitting]))
           (all |(and (not= ($ :status) :running) (quiet? rt ($ :id)))
                (values (get-in e [:session :family :children] {}))))))

(def methods
  "The feeds' reads and the idle wait."
  @{"session.wait_idle"
    (fn [rt conn p]
      (def id (or (p :id) (error "missing parameter id")))
      (unless (entries/live rt id) (errorf "no open session %s" id))
      (def deadline (+ (os/clock :monotonic) (get p :timeout 3600)))
      (while (not (quiet? rt id))
        (when (> (os/clock :monotonic) deadline) (errorf "session %s did not go idle in time" id))
        (ev/sleep 0.02))
      {:session id})
    "runtime.roster" (fn [rt conn p] (roster rt (p :root)))
    "runtime.traffic" (fn [rt conn p] (tuple/slice (get-in rt [:traffic (or (p :root) (error "missing parameter root"))] [])))})
