# Reading a Rust install's agent.db (`pa-log`'s SQLite database) without a
# SQLite library (decision D3): every query goes to the `sqlite3` program,
# read-only, one statement per run, and its `-json` output is parsed.
#
# sqlite3's `-json` mode writes a statement's rows as one JSON array, a row
# per line: "[{" for the first row, ",\n{" before each later one, each row an
# object of its columns in order ("col":value, NULL as null, integers bare,
# text as a JSON string), then "]\n" once the statement ends. A statement
# with no rows writes nothing at all, and two statements in one run would
# write two arrays back to back, so each run carries one statement. The
# program runs with `-batch -init /dev/null`, so a user's ~/.sqliterc cannot
# change the output mode.
#
# The schema (pa-log `schema.rs`) grew by numbered migrations: 1 stored a
# session's lines in `entries` (keyed by session id, with its file's final
# newline as a flag); 2 added the transcripts addressed by locator
# (`transcripts`, `transcript_lines`, byte for byte); 3 the agent state
# besides transcripts, by partition (`partitions`, `sources`, `kv`,
# `crashes`). A database is read by the tables it has.

(import ./std/json :as json)

(defn sqlite3-program
  "The sqlite3 program on the launch environment's PATH, or nil."
  [env]
  (find |(os/stat $) (map |(string $ "/sqlite3") (string/split ":" (get env "PATH" "")))))

(defn- read-stream-all [stream]
  (def buf @"")
  (while (ev/read stream 65536 buf))
  buf)

(defn parse-json-output
  ```The rows of one statement's sqlite3 `-json` output: an array of row
  objects, empty for no output. Raises on anything else.```
  [out]
  (cond
    (empty? out) @[]
    (not (and (string/has-prefix? "[{" out) (string/has-suffix? "}]\n" out)))
    (errorf "sqlite3 wrote %q, not one statement's -json rows" (string/slice out 0 (min 80 (length out))))
    (json/decode out)))

(defn query
  ```The rows `sql` (one statement) selects from the database `db`, through
  the sqlite3 program `program`, read-only. Raises with sqlite3's own message
  when it fails.```
  [program db sql]
  (def proc (os/spawn [program "-batch" "-init" "/dev/null" "-readonly" "-json" db sql] :p {:out :pipe :err :pipe}))
  (def out-ch (ev/chan 2))
  (ev/go (fn [] (ev/give out-ch [:out (read-stream-all (proc :out))])))
  (ev/go (fn [] (ev/give out-ch [:err (read-stream-all (proc :err))])))
  (def got (tabseq [_ :range [0 2] :let [[k v] (ev/take out-ch)]] k v))
  (def code (os/proc-wait proc))
  (os/proc-close proc)
  (unless (zero? code) (errorf "sqlite3: %s" (string/trim (got :err))))
  (parse-json-output (got :out)))

(def tables-query "The query that names the database's tables."
  "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name;")

(defn tables
  "The names of the tables in `db`, as a set."
  [program db]
  (tabseq [row :in (query program db tables-query)] (row :name) true))

(def transcripts-query
  "The query that reads every transcript's lines (migration 2), in order."
  (string "SELECT t.locator AS locator, hex(l.bytes) AS hex FROM transcripts t "
          "JOIN transcript_lines l ON l.transcript = t.id ORDER BY t.locator, l.seq;"))

(def entries-query
  ```The query that reads the sessions migration 1 kept as `entries` rows,
  in order, leaving out a session the transcripts table also holds.```
  (string "SELECT s.id AS id, s.imported_from AS source, s.trailing_newline AS trailing, hex(e.line) AS hex "
          "FROM sessions s JOIN entries e ON e.session = s.id "
          "WHERE s.id NOT IN (SELECT session FROM transcripts WHERE session IS NOT NULL) "
          "ORDER BY s.id, e.seq;"))

(def entries-only-query
  "entries-query for a database without the transcripts table (one migration 2 never ran on)."
  (string "SELECT s.id AS id, s.imported_from AS source, s.trailing_newline AS trailing, hex(e.line) AS hex "
          "FROM sessions s JOIN entries e ON e.session = s.id ORDER BY s.id, e.seq;"))

(defn- push-hex [buf text]
  (loop [i :range [0 (length text) 2]]
    (buffer/push-byte buf (scan-number (string/slice text i (+ i 2)) 16)))
  buf)

(defn transcripts
  ```The transcripts the database `db` of agent dir `agent-dir` holds:
  @{locator bytes}. Those of the transcripts table by their locator; a
  session only the entries table holds (migration 1) as its lines joined by
  newlines, with its file's final newline when it had one, under the file it
  was imported from, else <agent-dir>/sessions/<id>.jsonl.```
  [program db agent-dir]
  (def have (tables program db))
  (def found @{})
  (when (have "transcript_lines")
    (each row (query program db transcripts-query)
      (unless (found (row :locator)) (put found (row :locator) @""))
      (push-hex (found (row :locator)) (row :hex))))
  (when (and (have "entries") (have "sessions"))
    (def by-session @{})
    (each row (query program db (if (have "transcripts") entries-query entries-only-query))
      (def s (or (by-session (row :id))
                 (let [locator (if (string? (row :source)) (row :source) (string agent-dir "/sessions/" (row :id) ".jsonl"))
                       s @{:locator locator :lines @[] :trailing (= 1 (row :trailing))}]
                   (put by-session (row :id) s)
                   s)))
      (array/push (s :lines) (push-hex @"" (row :hex))))
    (eachp [_ s] by-session
      (unless (found (s :locator))
        (put found (s :locator) (buffer (string/join (s :lines) "\n") (if (s :trailing) "\n" ""))))))
  found)

(def partitions-query "The query that names the agent-state partitions (migration 3)."
  "SELECT scope FROM partitions ORDER BY scope;")
(def sources-query "The query that reads every partition's sources, in order."
  "SELECT scope, id, kind, spec, claim FROM sources ORDER BY scope, position;")
(def kv-query "The query that reads every partition's values."
  "SELECT scope, key, value FROM kv ORDER BY scope, key;")
(def crashes-query "The query that reads every partition's crash records, oldest first."
  "SELECT scope, record FROM crashes ORDER BY seq;")

(defn partitions
  ```The agent state `db` holds by partition: @{scope @{:sources [{:id :kind
  :spec :claim}] :values @{key text} :crashes [record-text]}}, every
  partition listed (empty ones too); empty for a database without them.```
  [program db]
  (def found @{})
  (when ((tables program db) "partitions")
    (each row (query program db partitions-query)
      (put found (row :scope) @{:sources @[] :values @{} :crashes @[]}))
    (defn part [scope] (or (found scope) (errorf "agent.db: a row of partition %s, which is not listed" scope)))
    (each row (query program db sources-query)
      (array/push ((part (row :scope)) :sources)
                  {:id (row :id) :kind (row :kind) :spec (row :spec) :claim (row :claim)}))
    (each row (query program db kv-query)
      (put ((part (row :scope)) :values) (row :key) (row :value)))
    (each row (query program db crashes-query)
      (array/push ((part (row :scope)) :crashes) (row :record))))
  found)
