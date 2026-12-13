# Session files: bringing a Rust install's transcripts into the Janet store
# once (decision D3), and writing transcripts back out as JSONL files
# (`export-jsonl`, `pa_core::session::store::export`).
#
# The import reads `<agent dir>/agent.db` through the `sqlite3` program when
# both are there (src/agent_db.janet: each transcript's lines, as hex, from
# the `transcripts` and `transcript_lines` tables, and an older database's
# `entries`), and the JSONL session files under `<agent dir>/sessions` the
# database does not hold. Each transcript is copied byte for byte, under the
# session id its header names, and marked with its locator so it is never
# imported twice; the files and the database are left as they were.

(import ./std/json :as json)
(import ./log :as log)
(import ./session :as session)
(import ./transcript :as transcript)
(import ./ai/models :as models)
(import ./agent_db :as agent-db)
(import ./agent_state :as agent-state)
(import ./std/natives :as natives)

(defn- jsonl-files [dir]
  (def out @[])
  (when (= :directory (os/stat dir :mode))
    (each name (sort (os/dir dir))
      (def path (string dir "/" name))
      (case (os/stat path :mode)
        :directory (array/concat out (jsonl-files path))
        :file (when (string/has-suffix? ".jsonl" name) (array/push out path)))))
  out)

(defn pending-ids
  ```The session ids that the JSONL files under `agent-dir`'s sessions/ the
  store has not imported name in their header, each read from its first
  line alone. A file whose first line is no session header names none (its
  import fails and reports it).```
  [store agent-dir]
  (seq [f :in (jsonl-files (string agent-dir "/sessions"))
        :unless (log/get-key store (string "import/" f))
        :let [line (when-let [h (file/open f :r)] (with [h h] (file/read h :line)))
              header (when line (try (json/decode line) ([_] nil)))]
        :when (and (dictionary? header) (= "session" (header :type)) (string? (header :id)))]
    (header :id)))

(defn import-transcript
  ```Copy one transcript (its locator and bytes) into the store under the
  session id its header names. Returns :imported, or :skipped when it was
  imported before or a session of its id is already held; raises when it is
  not a transcript. `at` (microseconds since the epoch) is when it was
  last written, which the catalog orders by (session/newest-first).```
  [store locator bytes &opt at]
  (def marker (string "import/" locator))
  (if (log/get-key store marker)
    :skipped
    # An older format is migrated on the way in, as a Rust build's load
    # rewrites its file (transcript/current-lines).
    (let [lines (transcript/current-lines (transcript/split-lines (string bytes)))
          rows (transcript/rows lines)
          header (or (transcript/header rows) (errorf "%s does not start with a session header" locator))
          id (header :id)
          # The transcript's last model: its id when the catalog's entry of
          # that id is the provider's, else "<provider>/<id>". One this
          # build's catalog lacks is kept all the same, and the session runs
          # on its provider's template (session/open), as Rust rebuilds an
          # unlisted id.
          model (last (keep |(let [[provider id] (case ($ :type)
                                                   "model_change" [($ :provider) ($ :modelId)]
                                                   "message" (if (= (get-in $ [:message :role]) "assistant")
                                                               [(get-in $ [:message :provider]) (get-in $ [:message :model])]
                                                               [])
                                                   [])]
                               (cond
                                 (not (string? id)) nil
                                 (or (not (string? provider))
                                     (= provider (string (get (try (models/find-model id) ([_] nil)) :provider))))
                                 id
                                 (string provider "/" id)))
                            rows))]
      (if (session/record store id)
        :skipped
        (do
          (each l (slice lines 0 -2) (log/append store (string "jsonl/" id) l))
          (log/append store (string "jsonl/" id) (last lines) at)
          (log/put-key store (string "session/" id)
                       {:id id :cwd (header :cwd) :model model :locator locator
                        :created (math/floor (/ (or (transcript/iso-ms (header :timestamp)) 0) 1000))})
          (log/put-key store marker {:session id :bytes (length bytes)})
          :imported)))))

(defn import-all
  ```Import the transcripts of a Rust install under `agent-dir` that the
  store does not have: agent.db's through sqlite3 (found on `env`'s PATH)
  when both are there, then the JSONL files under sessions/ the database did
  not hold. A transcript already marked is skipped by its locator alone: its
  lines are never read again. :skip-db leaves the database unread (every
  transcript it holds came in before: src/boot_import.janet). :before-file
  (fn []) runs before each transcript is written (the boot import's yield,
  where a stop ends it). Returns {:imported [locators] :skipped [...]
  :failed [[locator reason] ...] :bytes n}, :bytes the imported transcripts'
  size.```
  [store agent-dir &named env skip-db before-file]
  (def report @{:imported @[] :skipped @[] :failed @[] :bytes 0})
  (def skipped @{})
  (defn wanted? [locator]
    (if (log/get-key store (string "import/" locator))
      (do (put skipped locator true) false)
      true))
  (def db (string agent-dir "/agent.db"))
  (def program (agent-db/sqlite3-program (or env {})))
  # When each was last written: the database's record, else the file's mtime.
  (def times @{})
  (def from-db
    (if (and program (not skip-db) (os/stat db))
      (try (agent-db/transcripts program db agent-dir :wanted? wanted? :times times)
        ([err] (array/push (report :failed) [db (string err)]) @{}))
      @{}))
  (def sources (merge from-db (tabseq [f :in (jsonl-files (string agent-dir "/sessions"))
                                       :unless (or (from-db f) (skipped f) (not (wanted? f)))]
                                f (slurp f))))
  (each locator (sort (keys sources))
    (when before-file (before-file))
    (def at (or (times locator)
                (when-let [[sec ns] ((natives/function "fs" "modified") locator)] (+ (* sec 1000000) (div ns 1000)))))
    (def [ok r] (protect (import-transcript store locator (sources locator) at)))
    (cond
      (not ok) (array/push (report :failed) [locator (string r)])
      (= r :imported) (do (array/push (report :imported) locator)
                          (put report :bytes (+ (report :bytes) (length (sources locator)))))
      (put skipped locator true)))
  (put report :skipped (sort (keys skipped)))
  (table/to-struct report))

# ------------------------------------------------------------------
# Export

(defn export-jsonl
  ```Write saved transcripts as JSONL files under `out`, byte for byte as the
  store holds them. With :session (an id, or the start of exactly one), that
  session's transcript goes to <out>/<its file name>; without, every
  transcript goes to <out>/<its locator under `base`> (one outside it to
  <out>/other/<its path>), and the agent's other state with it, in the
  files a Rust build reads (agent_state/exported-files). A file already
  there is never overwritten. Returns {:written [paths] :unchanged [...] :failed [[locator reason] ...]}.```
  [store out &named session base]
  # A sub-agent's transcript is exported too: it is a session of its own.
  (def records (session/list-sessions store :subagents true))
  (def chosen
    (if session
      (let [exact (filter |(= ($ :id) session) records)
            matching (if (empty? exact) (filter |(string/has-prefix? session ($ :id)) records) exact)]
        (case (length matching)
          0 (errorf "no saved session has the id %s" session)
          1 matching
          (errorf "%s is the start of several session ids: %s" session
                  (string/join (sort (map |($ :id) matching)) ", "))))
      records))
  (def report @{:written @[] :unchanged @[] :failed @[]})
  (def prefix (when base (string base "/")))
  (defn write [source target bytes]
    # A file already there is :unchanged with the same bytes and refused with others.
    (def [ok r]
      (protect
        (if (os/stat target)
          (if (= (string (slurp target)) bytes)
            :unchanged
            (errorf "%s exists with other content" target))
          (do
            # Each directory on the way, for a relative `out` as for an absolute one.
            (def parts (slice (string/split "/" target) 0 -2))
            (for i 1 (inc (length parts))
              (def dir (string/join (slice parts 0 i) "/"))
              (unless (or (empty? dir) (os/stat dir)) (os/mkdir dir)))
            (spit target bytes)
            :written))))
    (if ok
      (array/push (report r) target)
      (array/push (report :failed) [source (string r)])))
  (each rec (sort-by |($ :locator) chosen)
    (def locator (rec :locator))
    (write locator
           (cond
             session (string out "/" (last (string/split "/" locator)))
             (and prefix (string/has-prefix? prefix locator)) (string out "/" (string/slice locator (length prefix)))
             (string out "/other" locator))
           (string/join (session/lines store (rec :id)))))
  # Every transcript (`--all`) brings the agent's other state along, in the
  # files a Rust build reads, under their places in the agent dir.
  (when (and base (nil? session))
    (each [path bytes] (agent-state/exported-files store base)
      (write (string base "/" path) (string out "/" path) bytes)))
  (table/to-struct report))

(defn stored-lines
  "The stored transcript lines of the session whose locator is `locator`, or nil."
  [store locator]
  (when-let [rec (find |(= ($ :locator) locator) (session/list-sessions store :subagents true))]
    (session/lines store (rec :id))))
