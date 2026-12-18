# Append-only history of normalized messages with exact recall by entry id.
# Visibility is separate: the model sees a projection that keeps every visible
# tool call paired with a result, replacing hidden results with a recall stub.
#
# A context opened with a log path is durable: every change is one JDN record per
# line ([:entry id message meta], [:hide id], [:show id], [:todos list]) appended
# natively before it takes effect, and open-context rebuilds the context by
# replaying the log. A torn final line (crash mid-append) is ignored; any other
# malformed record refuses the log. The append's fsync overlaps the work that follows
# it: it completes before the next record is appended and at sync-context (the end of
# every turn), so at most the last record is ever unsynced (store.odin, Log_Sync).
#
# A context may instead persist through a backend, (ctx :backend) = {:append (fn [record])
# :sync (fn [])}, given the same records: agent/omp-session.janet open-omp-context makes the
# OMP session file itself the durable history this way. The interface is the same.
#
# Compaction (agent/compaction.janet) is one more record, [:compaction first-kept message
# fields]: the projection then starts with message (the rendered summary) followed by the
# visible entries from history id first-kept on. The history itself keeps every entry
# (exact recall is unchanged); fields are the OMP compaction entry's own fields, which the
# OMP backend writes as a `compaction` entry naming first-kept's OMP id.

(defn new-context [&opt log]
  @{:history @[] :hidden @{} :log log :todos {:phases []}})

(defn- persist [ctx record]
  (cond
    (ctx :backend) ((get-in ctx [:backend :append]) record)
    (ctx :log) (native/append (ctx :log) (string/format "%j\n" record))))

# Returns once every record so far is fsynced.
(defn sync-context [ctx]
  (cond
    (ctx :backend) ((get-in ctx [:backend :sync]))
    (ctx :log) (native/sync (ctx :log))))

(defn- push-entry [ctx id message meta]
  (contract-decode (get message-contracts (message :role)) message)
  (assert (= id (length (ctx :history))) "history ids must be consecutive")
  (array/push (ctx :history) {:id id :message message :meta meta})
  id)

(defn record-entry [ctx message &opt meta]
  (def id (length (ctx :history)))
  (contract-decode (get message-contracts (message :role)) message)
  (persist ctx [:entry id message meta])
  (push-entry ctx id message meta))

(defn recall-entry [ctx id]
  (assert (and (int? id) (<= 0 id) (< id (length (ctx :history)))) "invalid history id")
  (get (ctx :history) id))

(defn evict-entry [ctx id]
  (recall-entry ctx id)
  (persist ctx [:hide id])
  (put (ctx :hidden) id true)
  id)

(defn restore-entry [ctx id]
  (recall-entry ctx id)
  (persist ctx [:show id])
  (put (ctx :hidden) id nil)
  id)

# The session todo list (agent/todo.janet, {:phases [...]}): persisted before it takes effect.
(def- max-todo-record (* 64 1024))

(defn set-todos [ctx list]
  (when (deep= list (ctx :todos)) (break list))
  (assert (<= (length (string/format "%j" list)) max-todo-record) "the todo list is too large to keep")
  (persist ctx [:todos list])
  (put ctx :todos list)
  list)

(defn- replay [ctx record]
  (assert (indexed? record) "malformed history record")
  (match (tuple ;record)
    [:entry id message meta] (push-entry ctx id message meta)
    [:hide id] (do (recall-entry ctx id) (put (ctx :hidden) id true))
    [:show id] (do (recall-entry ctx id) (put (ctx :hidden) id nil))
    # agent/todo.janet reads either recorded shape ({:phases ...}, or the older {:items ...}).
    [:todos list] (do (assert (dictionary? list) "malformed history record") (put ctx :todos list))
    [:compaction first-kept message fields] (do (recall-entry ctx first-kept)
                                              (put ctx :compaction {:first-kept first-kept :message message
                                                                    :fields fields :at (length (ctx :history))}))
    _ (error "malformed history record")))

(defn open-context [log]
  (def ctx (new-context))
  (when (os/stat log)
    (def lines (string/split "\n" (slurp log)))
    # The text after the final newline is a torn append, or empty.
    (each line (array/slice lines 0 -2)
      (def values (try (parse-all line) ([_] nil)))
      (assert (= 1 (length (or values []))) "malformed history record")
      (replay ctx (values 0))))
  (put ctx :log log))

# Replaces the projection of the entries before first-kept by message (a compaction
# summary), persisted before it takes effect. :at is the history length at that moment:
# usage recorded before it predates the compaction.
(defn compact-history [ctx first-kept message fields]
  (recall-entry ctx first-kept)
  (contract-decode (get message-contracts (message :role)) message)
  (persist ctx [:compaction first-kept message fields])
  (put ctx :compaction {:first-kept first-kept :message message :fields fields :at (length (ctx :history))}))

(defn visible-entries [ctx]
  (def from (get-in ctx [:compaction :first-kept] 0))
  (filter |(not (or (get (ctx :hidden) ($ :id)) (< ($ :id) from))) (ctx :history)))

(defn- call-ids [entry]
  (seq [b :in (get-in entry [:message :content]) :when (= :tool-call (b :type))] (b :id)))

(defn- stub [call entry-id]
  {:role :tool-result :id (call :id) :name (call :name) :error true
   :content [{:type :text :text (string "[result hidden; recall history entry " entry-id "]")}]})

(defn visible-messages [ctx]
  (def visible-calls @{})
  (each entry (visible-entries ctx) (each id (call-ids entry) (put visible-calls id true)))
  (def result-entries @{})
  (each entry (ctx :history)
    (when (= :tool-result (get-in entry [:message :role]))
      (put result-entries (get-in entry [:message :id]) entry)))
  (def out @[])
  (when-let [summary (get-in ctx [:compaction :message])] (array/push out summary))
  (each entry (visible-entries ctx)
    (def message (entry :message))
    (if (= :tool-result (message :role))
      (when (visible-calls (message :id)) (array/push out message))
      (do
        (array/push out message)
        (each b (message :content)
          (when (= :tool-call (b :type))
            (def result (result-entries (b :id)))
            (when (and result (get (ctx :hidden) (result :id)))
              (array/push out (stub b (result :id)))))))))
  out)

# Budget policy: a rough size estimate (JSON bytes / 4) is enough to keep the
# projection under a model's window; providers report exact usage afterwards.
# sizes (optional) caches each message's encoded length: recorded messages never change.
(defn estimate-tokens [messages &opt sizes]
  (defn size [m]
    (or (and sizes (sizes m))
        (let [n (length (json-encode m))] (when sizes (put sizes m n)) n)))
  (math/ceil (/ (sum (map size messages)) 4)))

# Hides the oldest visible tool results until the projection fits budget.
# Results after the latest assistant message (the step in progress) are kept,
# and nothing else is hidden: the history itself is never shortened.
# Returns the ids hidden.
(defn fit-context [ctx budget]
  (def history (ctx :history))
  (def current (or (find-index |(= :assistant (get-in $ [:message :role])) (reverse history)) 0))
  (def protected-from (- (length history) current 1))
  (def hidden @[])
  (var candidates
    (seq [entry :in (visible-entries ctx)
          :when (and (= :tool-result (get-in entry [:message :role]))
                     (< (entry :id) protected-from))]
      (entry :id)))
  (unless (ctx :sizes) (put ctx :sizes @{}))
  (while (and (not (empty? candidates)) (> (estimate-tokens (visible-messages ctx) (ctx :sizes)) budget))
    (array/push hidden (evict-entry ctx (first candidates)))
    (set candidates (slice candidates 1)))
  hidden)

# The model-facing way back to hidden content: the exact recorded message.
(defn recall-tool [ctx]
  {:name "recall" :description "Return the exact recorded message for a history entry id."
   :params [[:entry :integer true "history entry id shown in a hidden-result stub"]]
   :run (fn [args] (json-encode ((recall-entry ctx (args :entry)) :message)))})

# A bounded summary of the history for a client's transcript (the TUI reopening or
# attaching to a durable session): the newest limit rows (default 200) of user text,
# assistant text and tool calls with their results, each text cut to max-text bytes at a
# character boundary and the whole to max-total bytes. Rows: {:kind "user"|"text"|"tool"
# :text s :name s? :error bool?}; :total counts every row before the cut.
(defn- cut-text [text limit]
  (if (<= (length text) limit)
    text
    (do
      (var end limit)
      (while (and (> end 0) (= 0x80 (band (text end) 0xc0))) (-- end))
      (string (string/slice text 0 end) " …"))))

(defn history-summary [ctx &named limit max-text max-total]
  (def limit (or limit 200))
  (def max-text (or max-text 8000))
  (def max-total (or max-total (* 256 1024)))
  (def results @{})
  (each entry (ctx :history)
    (def m (entry :message))
    (when (= :tool-result (m :role)) (put results (m :id) m)))
  (def rows @[])
  (each entry (ctx :history)
    (def m (entry :message))
    (case (m :role)
      # A hidden entry (e.g. a stream rule's interrupt, agent/ttsr.janet) is the model's only.
      :user (let [text (text-of (m :content))]
              (unless (or (empty? text) (get-in entry [:meta :hidden])) (array/push rows {:kind "user" :text text})))
      :assistant
      (each b (m :content)
        (case (b :type)
          :text (unless (empty? (b :text)) (array/push rows {:kind "text" :text (b :text)}))
          :tool-call (let [r (results (b :id))]
                       (array/push rows {:kind "tool" :name (string (b :name))
                                         :text (if r (text-of (r :content)) "")
                                         :error (truthy? (and r (r :error)))}))))))
  (def total (length rows))
  (def out @[])
  (var bytes 0)
  (loop [row :in (reverse (array/slice rows (max 0 (- total limit))))
         :let [row (merge row {:text (cut-text (row :text) max-text)})]
         :until (> (+= bytes (+ 64 (length (row :text)))) max-total)]
    (array/insert out 0 row))
  {:rows out :total total})
