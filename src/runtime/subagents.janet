# The runtime's sub-agent ledger and the agents view's feeds (pa-runtime's
# `subagents/family.rs` and `daemon/handlers/feeds.rs`, pa-core's
# `session_engine::rlm_ledger` and `rlm_roster`).
#
# The ledger: every child a session's family spawns is a row kept in the
# agent store under rlm-ledger/<child id> — {:id :parent :root :name :task
# :status :result :error :worktree :created :updated} — written at spawn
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
# The feeds are live only and display only: never stored, never in a model's
# context. `runtime/roster` carries a root's rows (its own and its
# descendants') each time one changes, and `runtime.roster {root?}` reads
# them; `runtime/traffic` carries each message between a parent and a child,
# and `runtime.traffic {root}` reads the root's ring (the newest
# traffic-ring entries). A stopped root's row passivates (status
# "inactive").

(import ../log :as log)
(import ../session :as session)
(import ../engine/family :as family)
(import ../agent :as agent)
(import ../types :as types)
(import ./lanes :as lanes)
(import ./bus :as bus)
(import ../std/json :as json)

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
                          :created (os/clock :realtime) :updated (os/clock :realtime)}]
                 (log/put-key store (row-key (data :id)) row)
                 (write-display (rt :dir) (data :parent) (data :id)
                                {:type "rlm_subagent" :childId (data :id) :sessionName (data :name)
                                 :sessionDir (string (rt :dir) "/session-artifacts/" (data :parent) "/" (data :id))
                                 :sessionFile "" :prompt (data :task) :status "running"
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
                 (when-let [e (get-in rt [:sessions (data :parent)])]
                   (put (e :session) :owed-submitting true)
                   (ev/go (fn []
                            (def [ok err] (protect (when-let [text (agent/take-owed-continuation (e :session))]
                                                     (lanes/submit (e :lane) "follow-up" text))))
                            (put (e :session) :owed-submitting nil)
                            (unless ok
                              (types/scope-log (get-in e [:session :scope]) :warn
                                               "owed continuation failed" {:error (string err)})))
                          nil (ev/chan 1))))
      # A deleted child's row goes (its parent opened again does not seed
      # it); its display file reads "deleted" and is never written over.
      :deleted (do (log/delete-key store (row-key (data :id)))
                 (when-let [shown (try (json/decode (slurp (display-path (rt :dir) (data :parent) (data :id)))) ([_] nil))]
                   (write-display (rt :dir) (data :parent) (data :id) (merge shown {:status "deleted"}))))
      :traffic (let [ring (or (get-in rt [:traffic root]) (get-in (put-in rt [:traffic root] @[]) [:traffic root]))
                     entry {:root root :from (data :from) :to (data :to) :text (data :text)
                            :progress (data :progress) :at (os/clock :realtime)}]
                 (array/push ring entry)
                 (when (> (length ring) traffic-ring) (array/remove ring 0))
                 (bus/publish (rt :bus) "runtime/traffic" entry)))
    (unless (= kind :traffic) (publish-roster rt root))))

(defn reopen-children
  ```Seed open session `id`'s family with the children its ledger records;
  a child a dead or stopped daemon left running is listed as "failed".```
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
                             rows)))

(defn session-changed
  "A root session opened or stopped: its roster row changed."
  [rt id]
  (publish-roster rt (root-of (rt :store) id)))

(def methods
  "The feeds' reads."
  @{"runtime.roster" (fn [rt conn p] (roster rt (p :root)))
    "runtime.traffic" (fn [rt conn p] (tuple/slice (get-in rt [:traffic (or (p :root) (error "missing parameter root"))] [])))})
