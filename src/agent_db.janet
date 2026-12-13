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

(def locators-query
  ```The query that names every transcript the transcripts table holds
  (migration 2), with when it was last written (microseconds).```
  "SELECT locator, modified_ns / 1000 AS us FROM transcripts ORDER BY locator;")

(def sessions-query
  ```The query that names the sessions migration 1 kept as `entries` rows,
  leaving out a session the transcripts table also holds.```
  (string "SELECT id, imported_from AS source, trailing_newline AS trailing FROM sessions "
          "WHERE id NOT IN (SELECT session FROM transcripts WHERE session IS NOT NULL) ORDER BY id;"))

(def sessions-only-query
  "sessions-query for a database without the transcripts table (one migration 2 never ran on)."
  "SELECT id, imported_from AS source, trailing_newline AS trailing FROM sessions ORDER BY id;")

(defn- sql-list
  "An SQL list of `texts` as string literals: ('a','b''s')."
  [texts]
  (string "(" (string/join (map |(string "'" (string/replace-all "'" "''" $) "'") texts) ",") ")"))

(defn transcripts-query
  "The query that reads the lines of the transcripts at `locators` (migration 2), in order."
  [locators]
  (string "SELECT t.locator AS locator, hex(l.bytes) AS hex FROM transcripts t "
          "JOIN transcript_lines l ON l.transcript = t.id WHERE t.locator IN " (sql-list locators)
          " ORDER BY t.locator, l.seq;"))

(defn entries-query
  "The query that reads the `entries` rows of the sessions `ids` (migration 1), in order."
  [ids]
  (string "SELECT session AS id, hex(line) AS hex FROM entries WHERE session IN " (sql-list ids)
          " ORDER BY session, seq;"))

(def- batch-bytes
  ```How much of a query's text one run's list of names takes: an argument
  longer than Linux's 128 KiB MAX_ARG_STRLEN cannot be passed at all.```
  65536)

(defn- batches
  "`names` cut into runs whose SQL list stays under batch-bytes."
  [names]
  (def out @[])
  (var cur @[])
  (var size 0)
  (each n names
    (when (and (not (empty? cur)) (> (+ size (length n) 3) batch-bytes))
      (array/push out cur)
      (set cur @[])
      (set size 0))
    (array/push cur n)
    (+= size (+ (length n) 3)))
  (unless (empty? cur) (array/push out cur))
  out)

(defn- push-hex [buf text]
  (loop [i :range [0 (length text) 2]]
    (buffer/push-byte buf (scan-number (string/slice text i (+ i 2)) 16)))
  buf)

(defn transcripts
  ```The transcripts the database `db` of agent dir `agent-dir` holds that
  `wanted?` (a predicate on a locator; every one by default) asks for:
  @{locator bytes}. The names are read first and only the wanted
  transcripts' lines after, so a boot that finds every transcript imported
  reads no lines. Those of the transcripts table by their locator; a
  session only the entries table holds (migration 1) as its lines joined by
  newlines, with its file's final newline when it had one, under the file it
  was imported from, else <agent-dir>/sessions/<id>.jsonl. `times`, when
  given, gets each transcripts-table transcript's last write (microseconds
  since the epoch) by locator.```
  [program db agent-dir &named wanted? times]
  (def wanted? (or wanted? (fn [_] true)))
  (def have (tables program db))
  (def found @{})
  (when (have "transcript_lines")
    (def listed (query program db locators-query))
    (when times (each row listed (put times (row :locator) (row :us))))
    (def chosen (filter wanted? (map |($ :locator) listed)))
    (each batch (batches chosen)
      (each row (query program db (transcripts-query batch))
        (unless (found (row :locator)) (put found (row :locator) @""))
        (push-hex (found (row :locator)) (row :hex)))))
  (when (and (have "entries") (have "sessions"))
    (def by-session @{})
    (each row (query program db (if (have "transcripts") sessions-query sessions-only-query))
      (def locator (if (string? (row :source)) (row :source) (string agent-dir "/sessions/" (row :id) ".jsonl")))
      (when (and (not (found locator)) (wanted? locator))
        (put by-session (row :id) @{:locator locator :lines @[] :trailing (= 1 (row :trailing))})))
    (each batch (batches (sort (keys by-session)))
      (each row (query program db (entries-query batch))
        (array/push ((by-session (row :id)) :lines) (push-hex @"" (row :hex)))))
    (eachp [_ s] by-session
      (unless (or (found (s :locator)) (empty? (s :lines)))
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

(def subscriptions-query "The query that reads every partition's subscriptions (an event bus's), in order."
  "SELECT scope, id, source, spec FROM subscriptions ORDER BY scope, position;")

(defn partitions
  ```The agent state `db` holds by partition: @{scope @{:sources [{:id :kind
  :spec :claim}] :subscriptions [{:id :source :spec}] :values @{key text}
  :crashes [record-text]}}, every partition listed (empty ones too); empty
  for a database without them.```
  [program db]
  (def found @{})
  (def have (tables program db))
  (when (have "partitions")
    (each row (query program db partitions-query)
      (put found (row :scope) @{:sources @[] :subscriptions @[] :values @{} :crashes @[]}))
    (defn part [scope] (or (found scope) (errorf "agent.db: a row of partition %s, which is not listed" scope)))
    (each row (query program db sources-query)
      (array/push ((part (row :scope)) :sources)
                  {:id (row :id) :kind (row :kind) :spec (row :spec) :claim (row :claim)}))
    (when (have "subscriptions")
      (each row (query program db subscriptions-query)
        (array/push ((part (row :scope)) :subscriptions) {:id (row :id) :source (row :source) :spec (row :spec)})))
    (each row (query program db kv-query)
      (put ((part (row :scope)) :values) (row :key) (row :value)))
    (each row (query program db crashes-query)
      (array/push ((part (row :scope)) :crashes) (row :record))))
  found)

(def unfinished-tasks-query
  ```The query that reads the Rust runtime daemon's unfinished tasks (its
  lanes' `tasks` table), oldest first: what a daemon that died left queued
  or running.```
  (string "SELECT id, session, priority, state, prompt, trust, attempts, created, updated FROM tasks "
          "WHERE state IN ('queued','running') ORDER BY seq;"))

(defn unfinished-tasks
  "The unfinished tasks `db` holds (unfinished-tasks-query's rows), none for a database without the table."
  [program db]
  (if ((tables program db) "tasks") (query program db unfinished-tasks-query) @[]))

(def unfinished-sessions-query
  "The query that names the sessions the Rust runtime daemon's unfinished tasks belong to."
  "SELECT DISTINCT session FROM tasks WHERE state IN ('queued','running') ORDER BY session;")

(defn session-ids
  ```The sessions `db` names, as {:unfinished [ids] :stored [ids]}: those its
  unfinished tasks belong to (a superset of those its import revives) and
  those it keeps a transcript of (the transcripts table's, by the id its
  header names, and migration 1's sessions table's). Each list is empty for
  a database without its tables.```
  [program db]
  (def have (tables program db))
  (def stored (array/concat (if (have "transcripts") @["SELECT session FROM transcripts WHERE session IS NOT NULL"] @[])
                            (if (have "sessions") @["SELECT id AS session FROM sessions"] @[])))
  {:unfinished (if (have "tasks") (map |($ :session) (query program db unfinished-sessions-query)) [])
   :stored (if (empty? stored) [] (map |($ :session) (query program db (string (string/join stored " UNION ") " ORDER BY 1;"))))})
