# The agent's state besides transcripts, brought over from a Rust install
# once, and written back out in the files a Rust build reads
# (`pa_core::agent_state`: its import and its `export-jsonl` half).
#
# A Rust release keeps that state in agent.db's partitions (migration 3),
# each named by its file's kind and path (`cron:<path>`, `harness:<path>`,
# `reuse:<path>`, `event-bus:<path>`, `crashes:<path>`,
# `context-windows:<path>`, `mcp-catalog:<path>`), and reads a file until
# the database holds its partition. So both are read here: every partition
# the database holds (through sqlite3, src/agent_db.janet), then the files
# whose partition it does not.
#
#   cron         the jobs and claimed dispatches, into the scheduled-jobs
#                store (src/cron/store.janet); a job the store holds is
#                replaced only by a copy updated later
#   harness      the agent dir's own harness store: its memory, prompt and
#                subagent entries become harness/<kind>/<id> entries, and a
#                session's own (session-artifacts/<id>/harness/, a
#                sub-agent's session-artifacts/<parent>/session-artifacts/
#                <id>/harness/) that session's (src/continual.janet's
#                harness-local/<id>/); their Scheme skills do not run in the
#                Janet kernel and stay in the Rust store; its refinement
#                events become harness/refinement/<id> records
#   reuse        the reuse ledger (src/reuse.janet), while the store has none
#                or only the one a session's open read from the stale file
#   crashes      the crash log's records, onto the store's "crashes" stream
#   event-bus    its sources and subscriptions, into the Janet event
#                registry (events/import-rust-bus: what it cannot run is
#                reported as kept)
#   context-windows, mcp-catalog
#                stay in the Rust store: caches that refill
#   runtime-daemon, runtime-sources (no path)
#                stay too: the Rust runtime daemon's held sessions and the
#                timers it armed for the scheduled jobs, which the Janet
#                daemon arms from the jobs themselves
#
# Each partition or file is marked by name once it came in (or was kept),
# so it is never imported twice; the database and the files are left as
# they were.

(import ./std/json :as json)
(import ./log :as log)
(import ./lease :as lease)
(import ./reuse :as reuse)
(import ./transcript :as transcript)
(import ./agent_db :as agent-db)
(import ./cron/store :as cron-store)
(import ./events :as events)
(import ./continual :as continual)

(def harness-kinds "The Rust harness kinds a Janet session reads." ["memory" "prompt" "subagent"])

(defn- marker [name] (string "import/state/" name))

(defn- decode-text [x] (when (string? x) (json/decode x)))

(defn- import-harness [store doc prefix extra]
  (def entries (get doc :entries {}))
  (def kept @[])
  (eachp [kind by-id] entries
    (def kind (string kind))
    (eachp [id e] (if (dictionary? by-id) by-id {})
      (def key (string prefix "harness/" kind "/" id))
      (cond
        (not (index-of kind harness-kinds)) (array/push kept key)
        (log/get-key store key) nil
        (log/put-key store key (merge {:kind kind :name (string id) :text (get e :content "")
                                       :at (math/floor (/ (or (transcript/iso-ms (e :updated_at)) 0) 1000))}
                                      extra)))))
  # Its refinement events, as the digest reads a pass's record, keeping the
  # event for the export (it carries no applied edits: no rollback).
  (each ev (let [r (get doc :refinements)] (if (indexed? r) r []))
    (def key (string prefix "harness/refinement/" (get ev :id)))
    (unless (or (not (dictionary? ev)) (not (string? (ev :id))) (log/get-key store key))
      (def changes (get ev :changes []))
      (log/put-key store key (merge {:kind "refinement" :name (ev :id)
                                     :text (string (get ev :trigger "")
                                                   (if (empty? changes) "" (string " (" (string/join changes ", ") ")"))
                                                   "\nEvidence: " (get ev :evidence "") "\nExpected outcome: " (get ev :outcome ""))
                                     :at (math/floor (/ (or (transcript/iso-ms (ev :created_at)) 0) 1000))
                                     :event ev}
                                    extra))))
  (sort kept))

(defn- crash-record
  "A Rust crash log record ({sessionId kind message ...}) as the Janet crash log keeps one."
  [rec]
  (merge rec {:session (rec :sessionId) :error (rec :message)
              :at (math/floor (/ (or (transcript/iso-ms (rec :at)) 0) 1000))}))

(defn- import-crashes [store records]
  (each rec records
    (when (dictionary? rec) (log/append store "crashes" (crash-record rec)))))

(defn- crash-lines
  ```The records of a session-crashes.jsonl's text; an unterminated last line
  is an append a crash cut short, not a record.```
  [text]
  (def lines (string/split "\n" text))
  (def complete (if (string/has-suffix? "\n" text) lines (slice lines 0 -2)))
  (seq [l :in complete :unless (empty? (string/trim l))] (json/decode l)))

(defn import-all
  ```Import the agent state of the Rust install under `agent-dir` that the
  store `store` does not have: agent.db's partitions through sqlite3 (found
  on `env`'s PATH), then the files whose partition the database does not
  hold. `cron-store` is the scheduled-jobs store to fill (default: one over
  `store`); `registry` the running event registry an event bus's sources
  and subscriptions join (events/import-rust-bus). Returns {:imported [names] :kept [[name reason]] :skipped [names]
  :failed [[name reason]]}, each name a partition's scope or a file's path.```
  [store agent-dir &named env cron-store registry]
  (def cron (or cron-store (cron-store/make-store store)))
  (def report @{:imported @[] :kept @[] :skipped @[] :failed @[]})
  (def global-harness (lease/canonical-session-path (string agent-dir "/harness/harness_state.json")))
  (defn bring [name f]
    (cond
      (log/get-key store (marker name)) (array/push (report :skipped) name)
      (let [[ok r] (protect (f))]
        (cond
          (not ok) (array/push (report :failed) [name (string r)])
          (string? r) (do (array/push (report :kept) [name r]) (log/put-key store (marker name) {:kept r}))
          (do (array/push (report :imported) name) (log/put-key store (marker name) {:imported true}))))))
  (defn harness [path doc]
    # A session's own store: <agent dir>/session-artifacts/<id>/harness/harness_state.json,
    # a sub-agent's under its parent's: session-artifacts/<parent>/session-artifacts/<id>/harness/.
    (def own (peg/match ~(* ,(lease/canonical-session-path (string agent-dir "/session-artifacts")) "/"
                            (? (* (some (if-not "/" 1)) "/session-artifacts/"))
                            (<- (some (if-not "/" 1))) "/harness/harness_state.json" -1)
                        (lease/canonical-session-path path)))
    (def kept
      (cond
        (= (lease/canonical-session-path path) global-harness) (import-harness store doc "" {})
        own (import-harness store doc (continual/local-prefix (own 0)) {:scope "local"})))
    (cond
      (nil? kept) "not a harness store a Janet session reads"
      (empty? kept) nil
      (do (array/push (report :kept) [path (string "not Janet: " (string/join kept ", "))]) nil)))
  (def db (string agent-dir "/agent.db"))
  (def program (agent-db/sqlite3-program (or env {})))
  (def parts (if (and program (os/stat db))
               (try (agent-db/partitions program db)
                 ([err] (array/push (report :failed) [db (string err)]) @{}))
               @{}))
  (def held @{})
  (each scope (sort (keys parts))
    (def part (parts scope))
    # A scope with no path (`runtime-daemon`, `runtime-sources`) is the Rust
    # runtime daemon's own: its held sessions and its timers.
    (def colon (string/find ":" scope))
    (def [kind path] (if colon [(string/slice scope 0 colon) (string/slice scope (inc colon))] [scope nil]))
    (when path (put held path true))
    (def document |(decode-text (get-in part [:values "document"])))
    (bring scope
           (fn []
             (case kind
               "cron" (do (cron-store/import-state
                            cron {:jobs (map |(json/decode ($ :spec)) (part :sources))
                                  :dispatches (keep |(decode-text ($ :claim)) (part :sources))})
                        (cron-store/notify cron))
               "harness" (harness path (document))
               "reuse" (reuse/import-ledger store (document) :over-file true)
               "crashes" (import-crashes store (map json/decode (part :crashes)))
               "event-bus" (let [kept (events/import-rust-bus store (map |(json/decode ($ :spec)) (part :sources))
                                                             (map |(json/decode ($ :spec)) (part :subscriptions))
                                                             :registry registry)]
                             (unless (empty? kept)
                               (array/push (report :kept) [scope (string "not Janet: " (string/join kept "; "))])))
               "runtime-daemon" "the Rust runtime daemon's held sessions (its revival roster)"
               "runtime-sources" "the Rust runtime daemon's timers (the scheduled jobs are re-armed from their store)"
               "a cache that refills"))))
  # The files whose partition the database does not hold.
  (def files @[[:harness (string agent-dir "/harness/harness_state.json")]
               [:crashes (string agent-dir "/session-crashes.jsonl")]
               [:crashes (string agent-dir "/runtime-daemon/session-crashes.jsonl")]])
  (def artifacts (string agent-dir "/session-artifacts"))
  (when (= :directory (os/stat artifacts :mode))
    (each d (sort (os/dir artifacts))
      (array/push files [:cron (string artifacts "/" d "/scheduled-jobs.json")])))
  (each [kind path] files
    (unless (or (held (lease/canonical-session-path path)) (not (os/stat path)))
      (bring path
             (fn []
               (def text (string (slurp path)))
               (case kind
                 :harness (harness path (json/decode text))
                 :crashes (import-crashes store (crash-lines text))
                 :cron (do (cron-store/import-state cron (json/decode text)) (cron-store/notify cron)))))))
  (table/to-struct report))

# ------------------------------------------------------------------
# Export

(defn- rust-crash
  "A Janet crash log record as a Rust build's crash log keeps one."
  [rec]
  (merge (tabseq [[k v] :pairs rec :unless (index-of k [:session :error])] k v)
         {:sessionId (get rec :session :null) :kind (get rec :kind "kernel") :message (get rec :error (get rec :message ""))
          :location (get rec :location "") :thread (get rec :thread "")
          :at (if (number? (rec :at)) (transcript/iso-time (* 1000 (rec :at))) (get rec :at ""))}))

(defn exported-files
  ```The agent state `store` keeps, as the files a Rust build reads: [[path
  under the agent dir, bytes] ...], for the state it has. The scheduled jobs
  (scheduled-jobs.json), the reuse ledger (reuse/ledger.json), the memory
  and prompt harness entries (harness/harness_state.json, the Rust
  HarnessState, and each session's own in
  session-artifacts/<id>/harness/harness_state.json) and the crash log (runtime-daemon/session-crashes.jsonl).```
  [store]
  (def out @[])
  (when-let [jobs (log/get-key store "cron/jobs")]
    (array/push out ["scheduled-jobs.json" (string (json/encode {:jobs (get jobs :jobs []) :dispatches (get jobs :dispatches [])}) "\n")]))
  (when-let [ledger (log/get-key store reuse/ledger-key)]
    (array/push out ["reuse/ledger.json" (string (json/encode ledger) "\n")]))
  # The agent dir's harness store, then each session's own.
  (def sessions (distinct (map |(get (string/split "/" $) 1) (log/keys-with-prefix store "harness-local/"))))
  (each [prefix file] [["" "harness/harness_state.json"]
                       ;(map (fn [id]
                               (def parent (get (log/get-key store (string "rlm-ledger/" id)) :parent))
                               [(continual/local-prefix id)
                                (string "session-artifacts/" (if parent (string parent "/session-artifacts/") "")
                                        id "/harness/harness_state.json")])
                             sessions)]
    (def by-kind (tabseq [k :in harness-kinds] k @{}))
    # A pass's record is the Rust store's refinement event (an imported one's own).
    (def refinements
      (seq [key :in (log/keys-with-prefix store (string prefix "harness/refinement/"))
            :let [rec (log/get-key store key) r (rec :result)] :when (or (rec :event) r)]
        (or (rec :event)
            {:id (r :id) :trigger (r :summary)
             :changes (seq [e :in (r :appliedEdits) :when (e :applied)] (string (e :action) " " (e :kind) ":" (e :id)))
             :evidence (r :rationale) :outcome (r :expectedOutcome) :created_at (r :created_at)})))
    (each key (log/keys-with-prefix store (string prefix "harness/"))
      (def e (log/get-key store key))
      (when-let [m (by-kind (e :kind))]
        (def at (transcript/iso-time (* 1000 (get e :at 0))))
        (put m (e :name) {:id (e :name) :kind (e :kind) :title (get e :title (e :name)) :content (e :text)
                          :path (get e :path "") :reference {} :arguments {} :metadata {}
                          :source (get e :source "janet") :created_at (get e :created_at at)
                          :updated_at (get e :updated_at at) :version (get e :version 1)})))
    (unless (and (all empty? (values by-kind)) (empty? refinements))
      (array/push out [file (string (json/encode {:schema 1 :entries (merge {:skill {}} by-kind) :refinements refinements}) "\n")])))
  (def crashes (log/read-stream store "crashes"))
  (unless (empty? crashes)
    (array/push out ["runtime-daemon/session-crashes.jsonl"
                     (string/join (map |(string (json/encode (rust-crash $)) "\n") crashes))]))
  out)
