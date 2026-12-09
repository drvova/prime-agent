# Session files: bringing a Rust install's transcripts into the Janet store
# once (decision D3), and writing transcripts back out as JSONL files
# (`export-jsonl`, `pa_core::session::store::export`).
#
# The import reads `<agent dir>/agent.db` through the `sqlite3` program when
# both are there (no SQLite library is linked: the program is asked for each
# transcript's lines, as hex, from the `transcripts` and `transcript_lines`
# tables), and the JSONL session files under `<agent dir>/sessions` the
# database does not hold. Each transcript is copied byte for byte, under the
# session id its header names, and marked with its locator so it is never
# imported twice; the files and the database are left as they were.

(import ./std/json :as json)
(import ./log :as log)
(import ./session :as session)
(import ./transcript :as transcript)
(import ./ai/models :as models)

(def transcripts-query
  "The query that reads every transcript's lines from agent.db, in order."
  (string "SELECT t.locator AS locator, hex(l.bytes) AS hex FROM transcripts t "
          "JOIN transcript_lines l ON l.transcript = t.id ORDER BY t.locator, l.seq;"))

(defn sqlite3-program
  "The sqlite3 program on the launch environment's PATH, or nil."
  [env]
  (find |(os/stat $) (map |(string $ "/sqlite3") (string/split ":" (get env "PATH" "")))))

(defn- read-stream-all [stream]
  (def buf @"")
  (while (ev/read stream 65536 buf))
  buf)

(defn database-transcripts
  ```The transcripts agent.db holds, read through the sqlite3 program:
  @{locator bytes}. Raises with sqlite3's own message when it fails.```
  [program db]
  (def proc (os/spawn [program "-readonly" "-json" db transcripts-query] :p {:out :pipe :err :pipe}))
  (def out-ch (ev/chan 2))
  (ev/go (fn [] (ev/give out-ch [:out (read-stream-all (proc :out))])))
  (ev/go (fn [] (ev/give out-ch [:err (read-stream-all (proc :err))])))
  (def got (tabseq [_ :range [0 2] :let [[k v] (ev/take out-ch)]] k v))
  (def code (os/proc-wait proc))
  (os/proc-close proc)
  (unless (zero? code) (errorf "sqlite3: %s" (string/trim (got :err))))
  (def found @{})
  (unless (empty? (string/trim (got :out)))
    (each row (json/decode (got :out))
      (def bytes (or (found (row :locator)) (let [b @""] (put found (row :locator) b) b)))
      (def text (row :hex))
      (loop [i :range [0 (length text) 2]]
        (buffer/push-byte bytes (scan-number (string/slice text i (+ i 2)) 16)))))
  found)

(defn- jsonl-files [dir]
  (def out @[])
  (when (= :directory (os/stat dir :mode))
    (each name (sort (os/dir dir))
      (def path (string dir "/" name))
      (case (os/stat path :mode)
        :directory (array/concat out (jsonl-files path))
        :file (when (string/has-suffix? ".jsonl" name) (array/push out path)))))
  out)

(defn import-transcript
  ```Copy one transcript (its locator and bytes) into the store under the
  session id its header names. Returns :imported, or :skipped when it was
  imported before or a session of its id is already held; raises when it is
  not a transcript.```
  [store locator bytes]
  (def marker (string "import/" locator))
  (if (log/get-key store marker)
    :skipped
    (let [lines (transcript/split-lines (string bytes))
          rows (transcript/rows lines)
          header (or (transcript/header rows) (errorf "%s does not start with a session header" locator))
          id (header :id)
          # The transcript's last model, kept only when this build knows it.
          model (last (keep |(case ($ :type)
                               "model_change" ($ :modelId)
                               "message" (when (= (get-in $ [:message :role]) "assistant") (get-in $ [:message :model]))
                               nil)
                            rows))]
      (if (session/record store id)
        :skipped
        (do
          (each l lines (log/append store (string "jsonl/" id) l))
          (log/put-key store (string "session/" id)
                       {:id id :cwd (header :cwd) :model (when (and model (try (models/find-model model) ([_] nil))) model) :locator locator
                        :created (math/floor (/ (or (transcript/iso-ms (header :timestamp)) 0) 1000))})
          (log/put-key store marker {:session id :bytes (length bytes)})
          :imported)))))

(defn import-all
  ```Import the transcripts of a Rust install under `agent-dir` that the
  store does not have: agent.db's through sqlite3 (found on `env`'s PATH)
  when both are there, then the JSONL files under sessions/ the database did
  not hold. Returns {:imported [locators] :skipped [...] :failed [[locator
  reason] ...]}.```
  [store agent-dir &named env]
  (def report @{:imported @[] :skipped @[] :failed @[]})
  (def db (string agent-dir "/agent.db"))
  (def program (sqlite3-program (or env {})))
  (def from-db
    (if (and program (os/stat db))
      (try (database-transcripts program db)
        ([err] (array/push (report :failed) [db (string err)]) @{}))
      @{}))
  (def sources (merge from-db (tabseq [f :in (jsonl-files (string agent-dir "/sessions")) :unless (from-db f)]
                                f (slurp f))))
  (each locator (sort (keys sources))
    (def [ok r] (protect (import-transcript store locator (sources locator))))
    (if ok
      (array/push (report r) locator)
      (array/push (report :failed) [locator (string r)])))
  (table/to-struct report))

# ------------------------------------------------------------------
# Export

(defn export-jsonl
  ```Write saved transcripts as JSONL files under `out`, byte for byte as the
  store holds them. With :session (an id, or the start of exactly one), that
  session's transcript goes to <out>/<its file name>; without, every
  transcript goes to <out>/<its locator under `base`> (one outside it to
  <out>/other/<its path>). A file already there is never overwritten.
  Returns {:written [paths] :unchanged [...] :failed [[locator reason] ...]}.```
  [store out &named session base]
  (def records (session/list-sessions store))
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
  (each rec (sort-by |($ :locator) chosen)
    (def locator (rec :locator))
    (def target
      (cond
        session (string out "/" (last (string/split "/" locator)))
        (and prefix (string/has-prefix? prefix locator)) (string out "/" (string/slice locator (length prefix)))
        (string out "/other" locator)))
    (def bytes (string/join (session/lines store (rec :id))))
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
      (array/push (report :failed) [locator (string r)])))
  (table/to-struct report))

(defn stored-lines
  "The stored transcript lines of the session whose locator is `locator`, or nil."
  [store locator]
  (when-let [rec (find |(= ($ :locator) locator) (session/list-sessions store))]
    (session/lines store (rec :id))))
