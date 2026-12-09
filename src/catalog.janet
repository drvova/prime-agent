# The saved-session catalog (`pa_core::session::catalog`): one row per
# saved session, folded from its transcript and kept warm across reads, and
# the pages a listing walks.
#
# The fold of each session is cached on the store: a transcript that grew
# folds only its appended lines, an unchanged one answers from the cache. A
# listing's first page takes a snapshot of the order (newest activity first,
# the id breaking ties) and its cursor ("snapshot:<n>:<offset>") resumes that
# walk, so sessions that change between pages neither repeat nor go
# missing; a cursor whose snapshot is gone restarts the walk.

(import ./log :as log)
(import ./session :as session)
(import ./transcript :as transcript)
(import ./usage_scan :as usage-scan)

(def kept-snapshots "How many listing snapshots a store keeps for cursors." 8)

# The info sidecar (`catalog/info_sidecar.rs`): a session's fold is kept in
# the store too, under catalog/info/<id>, so a cold process folds only what
# was appended since instead of every transcript again. It is written when a
# listing had to fold a session cold, and when a session stops; it serves
# only at exactly this version, and only while the transcript still starts
# with the lines it folded (its line count and the last folded line's
# CRC-32), so a stale or foreign one is a cold fold, never a wrong row. Bump
# the version when the fold's state or its meaning changes.
(def info-sidecar-version "The fold state's format version." 1)

(defn- sidecar-key [id] (string "catalog/info/" id))

(defn- load-sidecar
  "The fold kept for session `id`, when it is current with `lines`; else nil."
  [store id lines]
  (when-let [kept (log/get-key store (sidecar-key id))
             n (kept :consumed)]
    (when (and (= (kept :version) info-sidecar-version) (<= n (length lines))
               (or (zero? n) (= (kept :last-crc) (log/crc32 (lines (dec n))))))
      (def bytes @"")
      (def text (kept :state))
      (loop [i :range [0 (length text) 2]]
        (buffer/push-byte bytes (scan-number (string/slice text i (+ i 2)) 16)))
      (unmarshal bytes))))

(defn- persist-sidecar [store id acc lines]
  (def n (acc :consumed))
  (log/put-key store (sidecar-key id)
               {:version info-sidecar-version :consumed n
                :last-crc (if (zero? n) 0 (log/crc32 (lines (dec n))))
                :state (string/join (map |(string/format "%02x" $) (marshal acc)))}))

(defn- cache-of [store]
  (or (store :catalog) (put store :catalog @{:folds @{} :snapshots @{} :next-snapshot 0}))
  (store :catalog))

(defn- trimmed [x] (when (string? x) (let [t (string/trim x)] (unless (empty? t) t))))

(defn info
  ```The catalog row of saved session `id`: {:path :id :cwd :rlmDepth :created
  :modified :messageCount :firstMessage :state}, and :name, :parentSessionPath,
  :model {:provider :modelId}, :usage and :thinkingLevel when it has them.
  :modified is the newest user or assistant message's time, else :created.```
  [store id]
  (def rec (or (session/record store id) (errorf "no saved session %s" id)))
  (def folds ((cache-of store) :folds))
  (def lines (session/lines store id))
  (def warm (folds id))
  (def acc (or warm
               (load-sidecar store id lines)
               @{:consumed 0 :message-count 0 :first-message "" :usage (usage-scan/scanner)}))
  (put folds id acc)
  (def cold-from (acc :consumed))
  # Fold the lines appended since the last read.
  (for i (acc :consumed) (length lines)
    (when-let [row (transcript/parse-row (lines i))]
      (case (row :type)
        "session" (put acc :header row)
        "session_info" (put acc :name (trimmed (row :name)))
        "session_state" (let [status (get-in row [:state :status])]
                          (when (string? status)
                            (put acc :state (if (index-of status ["hidden" "sleep"]) "archived" status))))
        "model_change" (when (and (string? (row :provider)) (string? (row :modelId)))
                         (put acc :model {:provider (row :provider) :modelId (row :modelId)}))
        "thinking_level_change" (when-let [level (trimmed (row :thinkingLevel))] (put acc :thinking-level level))
        "message"
        (let [m (row :message)]
          (update acc :message-count inc)
          (when (dictionary? m)
            (def role (m :role))
            (when (and (= role "assistant") (string? (m :provider)) (string? (m :model)))
              (put acc :model {:provider (m :provider) :modelId (m :model)}))
            (when (and (index-of role ["user" "assistant"]) (number? (m :timestamp)))
              (put acc :last-activity (max (or (acc :last-activity) 0) (m :timestamp))))
            (when (and (= role "user") (empty? (acc :first-message)))
              (put acc :first-message (transcript/content-text (m :content) " "))))))
      (usage-scan/fold-row (acc :usage) row)))
  (put acc :consumed (length lines))
  # A session this process had to fold is kept for the next one.
  (when (and (nil? warm) (> (length lines) cold-from)) (persist-sidecar store id acc lines))
  (def header (or (acc :header) {}))
  (def created (or (header :timestamp) (transcript/iso-time (* 1000 (rec :created)))))
  {:path (rec :locator) :id id :cwd (or (header :cwd) (rec :cwd) "")
   :rlmDepth (get header :rlmDepth 0) :created created
   :modified (if-let [ms (acc :last-activity)] (transcript/iso-time ms) created)
   :messageCount (acc :message-count) :firstMessage (acc :first-message)
   :state (if-let [s (acc :state)] {:status s} :null)
   :name (acc :name) :parentSessionPath (header :parentSession) :model (acc :model)
   :usage (usage-scan/summary (acc :usage)) :thinkingLevel (acc :thinking-level)})

(defn persist
  ```Bring session `id`'s fold current and keep it in the store (a stopping
  session's last rows, folded now rather than by the next process); a
  session the store does not keep has none.```
  [store id]
  (when (session/record store id)
    (info store id)
    (persist-sidecar store id (get-in (cache-of store) [:folds id]) (session/lines store id))))

(defn page
  ```A page of the catalog: {:rows [...] :remaining n :next-cursor c}, at most
  `limit` rows (default all) after `cursor` (from the previous page; nil
  starts a walk). :next-cursor is nil at the end.```
  [store &named cursor limit]
  (def cache (cache-of store))
  (def [snap-id order start]
    (if-let [[sid offset] (and cursor (peg/match ~(* "snapshot:" (<- (some (range "09"))) ":"
                                                     (<- (some (range "09"))) -1) cursor))
             order ((cache :snapshots) sid)]
      [sid order (scan-number offset)]
      (let [sid (string (cache :next-snapshot))
            rows (map |(info store ($ :id)) (session/list-sessions store))]
        (update cache :next-snapshot inc)
        (put (cache :snapshots) sid
             (map |($ :id) (sort rows (fn [a b] (or (> (a :modified) (b :modified))
                                                    (and (= (a :modified) (b :modified)) (< (a :id) (b :id))))))))
        (put (cache :snapshots) (string (- (cache :next-snapshot) kept-snapshots 1)) nil)
        [sid ((cache :snapshots) sid) 0])))
  (def rest (slice order (min start (length order))))
  (def walked (take (or limit (length rest)) rest))
  (def remaining (- (length rest) (length walked)))
  # A session deleted since the snapshot is passed over.
  {:rows (map |(info store $) (filter |(session/record store $) walked)) :remaining remaining
   :next-cursor (when (pos? remaining) (string "snapshot:" snap-id ":" (+ start (length walked))))})
