# The reuse ledger: whether stored harness entries earn their place by being
# reused (ported from pa-core reuse).
#
# A harness entry sits in every session's prompt, digest or kernel, so an
# entry used only in the session that made it costs at least what it saved.
# The ledger keeps, per entry, when it was created, offered to a session and
# used, by which session and in which project: counts, timestamps, session
# ids and a hash of the project directory, never an entry's content.
#
# "Reused" means used in a session other than the one that created it. When
# the creating session was not observed (an entry older than the ledger),
# the first session that saw the entry stands in for it, which can only
# undercount reuse.
#
# An entry is created by harness-put, offered when a session opens with it in
# its prompt, digest or kernel, used when harness-get reads it or a
# harness-query returns it, and forgotten when harness-delete removes it.
# The ledger only informs: nothing here deletes or demotes an entry.
#
# It is one key of the agent store (src/log.janet), "reuse/ledger", in the
# Rust release's ledger.json shape ({schema, entries: {key: record}}), which
# `import-file` reads once. Every change is one read-modify-write under the
# store's fiber lock, so sessions recording at once lose nothing. It is
# bounded: max-entries entries and max-recent-sessions sessions per entry; a
# session evicted from an entry's recent list and seen again counts as new.

(import ./log :as log)
(import ./schedule :as schedule)
(import ./std/sha256 :as sha256)
(import ./std/json :as json)

(def ledger-key "The agent-store key that holds the ledger." "reuse/ledger")
(def max-entries "The most entries the ledger keeps; the least recently active go first." 512)
(def max-recent-sessions "The most sessions one entry remembers by id." 16)
(def unused-after-sessions
  "An entry offered to this many sessions after its creator's and used by none is \"unused\"."
  3)
(def- max-ledger-bytes (* 4 1024 1024))

(def events "What can happen to an entry." [:created :created-if-unknown :offered :used])

(defn parse-key
  ```The parts of a ledger key: [:skill name] for skill/<name>, [:harness kind
  id] for harness/<kind>/<id>, or nil for text that is not one.```
  [text]
  (def slash (string/find "/" text))
  (when slash
    (def head (string/slice text 0 slash))
    (def rest (string/slice text (inc slash)))
    (case head
      "skill" (unless (empty? rest) [:skill rest])
      "harness" (when-let [s (string/find "/" rest)
                           kind (string/slice rest 0 s)
                           id (string/slice rest (inc s))]
                  (when (and (index-of kind ["prompt" "memory" "skill" "subagent" "refinement"])
                             (not (empty? id)))
                    [:harness kind id]))
      nil)))

(defn project-id
  "The ledger's name for a project directory: a hash, never the path."
  [dir]
  (string/slice (sha256/digest dir) 0 16))

(defn standing
  ```Whether an entry has earned its place: "new" (too few later sessions
  have seen it), "unused" (offered to unused-after-sessions later sessions,
  used by none), "used-once" or "reused" (by sessions other than its creator).```
  [record]
  (def used (record :usedElsewhere))
  (cond
    (and (= used 0) (>= (record :offeredElsewhere) unused-after-sessions)) "unused"
    (= used 0) "new"
    (= used 1) "used-once"
    "reused"))

# The lock rides on the store itself: a module-level table of stores would
# hold a closed store's stream, which a kernel thread's start then copies.
(defn- with-lock [st f]
  (def lock (or (st :reuse-lock) (let [c (ev/chan 1)] (ev/give c true) (put st :reuse-lock c) c)))
  (ev/take lock)
  (defer (ev/give lock true) (f)))

(defn- thaw
  "The ledger's entries as a table of key text to a mutable record."
  [ledger]
  (def out @{})
  (eachp [k record] (get ledger :entries {})
    (put out (string k) (merge record {:recent (map |(merge $) (get record :recent []))})))
  out)

(defn entries
  "The ledger's records by key text."
  [st]
  (thaw (log/get-key st ledger-key {})))

(defn record-of
  "The record of key `text`, or nil."
  [st text]
  (get-in (log/get-key st ledger-key {}) [:entries (keyword text)]))

(defn apply-event
  ```Apply one `event` of `session` (in project id `project`, at ISO time `at`)
  to the entry `key` in `table` (key text -> record).```
  [table event key session project at]
  (defn fresh [observed]
    @{:created {:session session :project project :at at :observed observed}
      :offeredSessions 0 :offeredElsewhere 0 :uses 0 :usesElsewhere 0 :usedElsewhere 0
      :recent @[]})
  (case event
    :created (put table key (fresh "created"))
    :created-if-unknown (unless (table key) (put table key (fresh "created")))
    (do
      (unless (table key) (put table key (fresh "first-seen")))
      (def record (table key))
      (def elsewhere (not= (get-in record [:created :session]) session))
      (def recent (record :recent))
      (def mark
        (or (find |(= ($ :session) session) recent)
            (do
              (when (>= (length recent) max-recent-sessions)
                (var oldest 0)
                (for i 1 (length recent)
                  (when (neg? (compare ((recent i) :lastAt) ((recent oldest) :lastAt))) (set oldest i)))
                (array/remove recent oldest))
              (def m @{:session session :project project :offered false :uses 0 :lastAt at})
              (array/push recent m)
              m)))
      (put mark :lastAt at)
      (case event
        :offered (do
                   (unless (mark :offered)
                     (put mark :offered true)
                     (update record :offeredSessions inc)
                     (when elsewhere (update record :offeredElsewhere inc)))
                   (put record :lastOfferedAt at))
        :used (do
                (update mark :uses inc)
                (update record :uses inc)
                (when elsewhere
                  (update record :usesElsewhere inc)
                  (when (= (mark :uses) 1) (update record :usedElsewhere inc)))
                (put record :lastUsedAt at))
        (errorf "reuse: unknown event %v" event))))
  table)

(defn- last-active [record]
  (reduce (fn [a b] (if (and b (pos? (compare b a))) b a))
          (get-in record [:created :at])
          [(record :lastUsedAt) (record :lastOfferedAt)]))

(defn- write [st table]
  (while (> (length table) max-entries)
    (var oldest nil)
    (eachp [k record] table
      (when (or (nil? oldest) (neg? (compare (last-active record) (last-active (table oldest)))))
        (set oldest k)))
    (put table oldest nil))
  (log/put-key st ledger-key {:schema 1 :entries table}))

(defn record
  ```Record `event` (one of `events`) for each of `keys` (key texts), by
  `session` working in the directory `project`, at `at` (ISO; now unless given).```
  [st event keys session project &opt at]
  (unless (index-of event events) (errorf "reuse: unknown event %v" event))
  (unless (empty? keys)
    (def stamp (or at (schedule/iso (math/floor (* 1000 (os/clock :realtime))))))
    (def pid (project-id project))
    (with-lock st (fn []
                    (def table (entries st))
                    (each key keys (apply-event table event key session pid stamp))
                    (write st table)))))

(defn forget
  "Remove the records of `keys`."
  [st keys]
  (with-lock st (fn []
                  (def table (entries st))
                  (each key keys (put table key nil))
                  (write st table))))

(def- file-origin-key
  "Set while the store's ledger is the one a session's open read from the Rust ledger file."
  "reuse/ledger-from-file")

(defn import-ledger
  ```Bring a parsed Rust ledger ({schema, entries}) into the store, only while
  the store holds no ledger (a damaged one, not a ledger, is ignored: the
  ledger only informs). With :over-file (agent.db's `reuse:` partition,
  which the boot imports after sessions may have opened), a ledger read
  from the Rust file gives way too: a Rust release writes the file no more
  once the database holds its partition, so the partition is the newer.
  Returns the number of records imported.```
  [st parsed &named over-file]
  (if (and (or (nil? (log/get-key st ledger-key)) (and over-file (log/get-key st file-origin-key)))
           (dictionary? parsed) (dictionary? (parsed :entries)))
    (with-lock st (fn []
                    (def table (thaw parsed))
                    (write st table)
                    (when (log/get-key st file-origin-key) (log/delete-key st file-origin-key))
                    (length table)))
    0))

(defn import-file
  ```Bring the Rust release's ledger file at `path` into the store once
  (import-ledger), only a readable file of at most 4 MiB, marked as read
  from the file. Returns the number of records imported.```
  [st path]
  (def stat (os/stat path))
  (if (or (log/get-key st ledger-key) (nil? stat) (> (stat :size) max-ledger-bytes))
    0
    (let [n (import-ledger st (try (json/decode (slurp path)) ([_] nil)))]
      (when (pos? n) (log/put-key st file-origin-key true))
      n)))

(defn report
  ```One row per harness entry in `listed` ([{:kind :name :text}]), with what
  the ledger knows of its reuse; `session` is the session asking. The counts
  leave out the creating session, except :own_uses.```
  [st listed &opt session]
  (def ledger (log/get-key st ledger-key {}))
  (map (fn [e]
         (def key (string "harness/" (e :kind) "/" (e :name)))
         (def r (get-in ledger [:entries (keyword key)]))
         (def bytes (length (or (e :text) "")))
         {:key key :kind (e :kind) :name (e :name)
          :standing (if r (standing r) "new")
          :created_at (when r (get-in r [:created :at]))
          :creator_known (truthy? (and r (= (get-in r [:created :observed]) "created")))
          :created_here (truthy? (and r session (= (get-in r [:created :session]) session)))
          :offered_sessions (if r (r :offeredElsewhere) 0)
          :used_sessions (if r (r :usedElsewhere) 0)
          :uses (if r (r :usesElsewhere) 0)
          :own_uses (if r (- (r :uses) (r :usesElsewhere)) 0)
          :last_used_at (when r (r :lastUsedAt))
          :prompt_bytes bytes
          :prompt_tokens (math/ceil (/ bytes 4))})
       listed))

# ------------------------------------------------------------------
# The `prime-agent reuse` listing and prune (pa-core reuse/report.rs)

(defn- listing-row [listed record]
  (def bytes (listed :prompt-bytes))
  {:key (listed :key) :store (listed :store) :kind (listed :kind) :name (listed :name)
   :standing (if record (standing record) "new")
   :createdAt (when record (get-in record [:created :at]))
   :creatorKnown (truthy? (and record (= (get-in record [:created :observed]) "created")))
   :createdHere false
   :offeredSessions (if record (record :offeredElsewhere) 0)
   :usedSessions (if record (record :usedElsewhere) 0)
   :uses (if record (record :usesElsewhere) 0)
   :ownUses (if record (- (record :uses) (record :usesElsewhere)) 0)
   :lastUsedAt (when record (record :lastUsedAt))
   :promptBytes bytes :promptTokens (math/ceil (/ bytes 4))
   :removable (listed :removable)})

(defn listing
  ```Every installed skill in `skills` ([{:name :kind :prompt-bytes
  :removable}]) and every global harness entry of store `st`, with what the
  ledger knows of its reuse: the rows `prime-agent reuse list` prints
  (camelCase, as the Rust release's JSON). A harness entry costs its text's
  bytes.```
  [st skills]
  (def ledger (log/get-key st ledger-key {}))
  (defn record [key] (get-in ledger [:entries (keyword key)]))
  [;(map |(listing-row {:key (string "skill/" ($ :name)) :store "skill" :kind (string ($ :kind)) :name ($ :name)
                        :prompt-bytes ($ :prompt-bytes) :removable ($ :removable)}
                       (record (string "skill/" ($ :name))))
         skills)
   ;(map (fn [key]
           (def e (log/get-key st key))
           (listing-row {:key key :store "harness" :kind (e :kind) :name (e :name)
                         :prompt-bytes (length (or (e :text) "")) :removable true}
                        (record key)))
         (log/keys-with-prefix st "harness/"))])

(defn- remove-tree
  "Remove `p` and what it holds; a symbolic link is removed, never followed (Rust's remove_dir_all)."
  [p]
  (if (= :directory (os/lstat p :mode))
    (do (each f (os/dir p) (remove-tree (string p "/" f))) (os/rmdir p))
    (os/rm p)))

(defn prune
  ```Remove the entries the user named by `keys`: a skill of `skills`
  ([{:name :file :base-dir :removable}]) from their own skills directory
  (its directory, or its file for a single-file skill) or a global harness
  entry of store `st`, and their ledger records. Every key is checked
  before anything is removed. Returns [{:key :removed}].```
  [st skills keys]
  (def planned
    (seq [text :in keys]
      (def key (or (parse-key text)
                   (errorf "%j is not a reuse key (skill/<name> or harness/<kind>/<id>)" text)))
      (case (first key)
        :skill (let [skill (or (find |(= ($ :name) (key 1)) skills) (errorf "no skill named %j" (key 1)))]
                 (unless (skill :removable)
                   (errorf "skill %j is not in your skills directory (%s): remove it where it is installed"
                           (key 1) (skill :file)))
                 [text skill])
        :harness (do (unless (log/get-key st text) (errorf "no global harness entry %j" text))
                   [text nil]))))
  (def pruned
    (seq [[key skill] :in planned]
      (if skill
        (let [target (if (string/has-suffix? "/SKILL.md" (skill :file)) (skill :base-dir) (skill :file))]
          (remove-tree target)
          {:key key :removed target})
        (do (log/delete-key st key) {:key key :removed (st :path)}))))
  (forget st (map first planned))
  pruned)
