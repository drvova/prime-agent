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
#                events become harness/refinement/<id> records, joined by
#                each pass's result (its edits' before and after), which a
#                rollback reverts: the cross-session ones from
#                harness/refinement_history.jsonl (a file), a session's own
#                from its transcript's prime-agent.refinement rows
#   reuse        the reuse ledger (src/reuse.janet), while the store has none
#                or only the one a session's open read from the stale file
#   crashes      the crash log's records, onto the store's "crashes" stream
#   event-bus    its sources and subscriptions, into the Janet event
#                registry (events/import-rust-bus: what it cannot run is
#                reported as kept)
#   context-windows, mcp-catalog
#                stay in the Rust store: caches that refill
#   runtime-daemon (no path)
#                the Rust runtime daemon's held sessions: the unfinished
#                tasks of each (agent.db's `tasks`) become the Janet lanes'
#                records, for the Janet daemon to revive (`:revive`), and
#                the programs its commands left running are reaped
#   checkpoints  (files) a Rust shadow store's session record logs
#                (checkpoints/<digest>/sessions/<id>.jsonl), carried into
#                the session's Janet index (checkpoints/import-rust)
#   runtime-sources (no path)
#                stays: the timers the Rust daemon armed for the scheduled
#                jobs, which the Janet daemon arms from the jobs themselves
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
(import ./kernel/orphan_journal :as orphans)
(import ./checkpoints :as checkpoints)
(import ./revival :as revival)
(import ./types :as types)

(def harness-kinds "The Rust harness kinds a Janet session reads." ["memory" "prompt" "subagent"])

(defn- marker [name] (string "import/state/" name))

(defn- decode-text [x] (when (string? x) (json/decode x)))

(defn- entry-at [e] (math/floor (/ (or (transcript/iso-ms (get e :updated_at)) 0) 1000)))

(defn- janet-entry
  ```A Rust harness entry (refinement's HarnessEntry: id, kind, title,
  content, path, source, created_at, updated_at, version) as the Janet store
  keeps one, its title and the fields export-jsonl writes back kept.```
  [kind id e extra]
  (merge {:kind kind :name (string id) :text (get e :content "") :at (entry-at e)}
         (tabseq [k :in [:title :path :source :created_at :updated_at] :let [v (get e k)]
                  :when (and (string? v) (not (empty? v)))]
           k v)
         (if (int? (get e :version)) {:version (e :version)} {})
         extra))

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
        (log/put-key store key (janet-entry kind id e extra)))))
  # Its refinement events, as the digest reads a pass's record, keeping the
  # event for the export (it carries no applied edits: its pass's result,
  # which a rollback reverts, is in the refinement history: import-results).
  (each ev (let [r (get doc :refinements)] (if (indexed? r) r []))
    (def key (string prefix "harness/refinement/" (get ev :id)))
    (when (and (dictionary? ev) (string? (ev :id)))
      (def changes (get ev :changes []))
      (log/put-key store key (merge {:kind "refinement" :name (ev :id)
                                     :text (string (get ev :trigger "")
                                                   (if (empty? changes) "" (string " (" (string/join changes ", ") ")"))
                                                   "\nEvidence: " (get ev :evidence "") "\nExpected outcome: " (get ev :outcome ""))
                                     :at (math/floor (/ (or (transcript/iso-ms (ev :created_at)) 0) 1000))}
                                    extra
                                    # A result its history brought first stays.
                                    (or (log/get-key store key) {})
                                    {:event ev}))))
  (sort kept))

(def rust-audit-type
  "The custom row a Rust session keeps each of its refinement passes' results in (refine.rs REFINEMENT_AUDIT_CUSTOM_TYPE)."
  "prime-agent.refinement")

(defn- import-results
  ```Rust refinement results (pa-core RefinementResult: id, summary,
  rationale, expectedOutcome, appliedEdits with their before and after
  entries, rollbackOf, scope) as the records a Janet rollback reverts
  (refinement/history), under `prefix` (the store whose entries they
  edited): each joins the record its harness store's event made, or is one.```
  [store prefix results extra]
  (each r results
    (when (and (dictionary? r) (string? (r :id)) (indexed? (r :appliedEdits)))
      (defn entry [e] (when (dictionary? e) (janet-entry (string (e :kind)) (e :id) e extra)))
      (def result {:id (r :id) :summary (get r :summary "") :rationale (get r :rationale "")
                   :expectedOutcome (get r :expectedOutcome "") :rollbackOf (r :rollbackOf) :scope (r :scope)
                   :appliedEdits (seq [e :in (r :appliedEdits) :when (dictionary? e)]
                                   (merge (tabseq [k :in [:action :kind :id :title :content :path :reason :error]
                                                   :let [v (e k)] :when (string? v)]
                                            k v)
                                          {:applied (= true (e :applied))}
                                          (if-let [b (entry (e :before))] {:before b} {})
                                          (if-let [a (entry (e :after))] {:after a} {})))})
      (def key (string prefix "harness/refinement/" (r :id)))
      # A Rust id is refine_<the ISO time's first 17 digits>: its pass's time.
      (def at (when-let [[y mo d h mi sec] (peg/match ~(* "refine_" (<- 4) (<- 2) (<- 2) (<- 2) (<- 2) (<- 2)) (r :id))]
                (transcript/iso-ms (string y "-" mo "-" d "T" h ":" mi ":" sec ".000Z"))))
      (def changes (seq [e :in (result :appliedEdits) :when (e :applied)] (string (e :action) " " (e :kind) ":" (e :id))))
      (log/put-key store key
                   (merge {:kind "refinement" :name (r :id)
                           :text (string (result :summary) (if (empty? changes) "" (string " (" (string/join changes ", ") ")"))
                                         "\nEvidence: " (result :rationale) "\nExpected outcome: " (result :expectedOutcome))
                           :at (math/floor (/ (or at 0) 1000))}
                          extra (or (log/get-key store key) {}) {:result result})))))

(def- own-harness-tail
  "The end of a session's own harness store's path, its id captured."
  ~(* "/session-artifacts/" (<- (some (if-not "/" 1))) "/harness/harness_state.json" -1))

(defn session-artifact-dir
  ```The artifact directory of the session whose transcript is at `locator`
  (pa-core's `get_session_artifact_dir`): session-artifacts/<id> beside its
  transcript's directory. A root session's transcript under
  <agent dir>/sessions/ has <agent dir>/session-artifacts/<id>; a
  sub-agent's, kept in its parent's artifact dir
  (session-artifacts/<parent>/<child>/), has its own under its parent's
  tree: session-artifacts/<parent>/session-artifacts/<child>.```
  [locator id]
  (def slashes (string/find-all "/" locator))
  (string (string/slice locator 0 (get slashes (- (length slashes) 2) 0)) "/session-artifacts/" id))

(defn- crash-record
  "A Rust crash log record ({sessionId kind message ...}) as the Janet crash log keeps one."
  [rec]
  (merge rec {:session (rec :sessionId) :error (rec :message)
              :at (math/floor (/ (or (transcript/iso-ms (rec :at)) 0) 1000))}))

(defn- import-crashes [store records]
  (each rec records
    (when (dictionary? rec) (log/append store "crashes" (crash-record rec)))))

(def- rust-task-kinds
  "A Rust lane priority as the Janet lane's task kind (an event's or background work's turn runs as a prompt)."
  {"steer" "steer" "prompt" "prompt" "follow_up" "follow-up" "event" "prompt" "background" "prompt"})

(defn- import-held
  ```The Rust runtime daemon's held sessions (held.rs: `sessions` in the
  `runtime-daemon` partition, {id {path cwd daemonPid dormant}}) and their
  unfinished tasks (`tasks`, agent_db/unfinished-tasks), as the next Rust
  daemon's boot revives them. A session a live daemon still holds (its
  transcript's lease has a live owner) is not taken: an error, retried on
  the next boot. The programs the dead daemon's commands left running
  (its journal, runtime-daemon/<id>.orphans.jsonl, by that daemon's pid)
  are reaped here, since the session may be open already (a scheduled
  job's wake); their count is kept for the revived turn's notice.
  Each unfinished task becomes the Janet lanes' record (a running one with
  its run's start as :pickedUpMs, for the revival's verdict on how far it
  got); a task with an empty prompt, a Rust notice turn over the Rust
  daemon's own inbox rows, is brought in only when it was running (its
  revival judges it by its agent_message row), else it has nothing to run
  here. Returns {:revive [ids
  with work brought in now] :notices [task ids left]}: a task an earlier,
  failed import brought in is the daemon's boot revival's (runtime/revive)
  by now, so its session is not revived again. Sessions go in id order.```
  [store agent-dir roster tasks]
  (def revive @[])
  (def notices @[])
  # A notice turn (an empty prompt: the turn reads the inbox rows the Rust
  # daemon delivered) is brought in when it was running, for its revival
  # to judge by its transcript (its agent_message row); a queued one's rows
  # are in the Rust daemon's inbox, nothing this build can run.
  (defn runnable? [t] (or (not (empty? (t :prompt))) (= (t :state) "running")))
  # An entry without its transcript or daemon is passed over, as held.rs's `Held::of` does.
  (each [k held] (sort-by |(string (first $)) (filter (fn [[_ h]] (and (dictionary? h) (string? (h :path)) (int? (h :daemonPid))))
                                                       (pairs roster)))
    (def id (string k))
    (def path (held :path))
    (when-let [owner (lease/live-owner agent-dir path)]
      (unless (= (owner :pid) (lease/own-pid))
        (errorf "session %s is still held by a running daemon (pid %v)" id (owner :pid))))
    (def own (filter |(= ($ :session) id) tasks))
    (array/concat notices (map |($ :id) (filter |(not (runnable? $)) own)))
    (def work (filter runnable? own))
    (unless (or (empty? work) (log/get-key store (string "session/" id)))
      (errorf "session %s has unfinished tasks and its transcript is not in the store" id))
    # Their count joins the revived turn's notice (revival/rust-reaped-key).
    (def reaped (length (orphans/reap (string agent-dir "/runtime-daemon/" id ".orphans.jsonl") (held :daemonPid))))
    # Only a session revival takes up (it has work) keeps one.
    (when (and (pos? reaped) (not (empty? work)))
      (log/put-key store (revival/rust-reaped-key id) {:count (+ reaped (get (log/get-key store (revival/rust-reaped-key id)) :count 0))}))
    (def fresh (filter |(nil? (log/get-key store (string "task/" ($ :id)))) work))
    (each t fresh
      (log/put-key store (string "task/" (t :id))
                   (merge {:id (t :id) :session id :kind (get rust-task-kinds (t :priority) "prompt")
                           :text (t :prompt) :status (t :state) :attempts (t :attempts)
                           :at (/ (t :created) 1000) :trust (t :trust) :source "rust-daemon"}
                          (if (= (t :state) "running") {:pickedUpMs (t :updated)} {}))))
    (unless (empty? fresh) (array/push revive id)))
  {:revive (sort revive) :notices notices})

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
  and subscriptions join (events/import-rust-bus). :skip-db leaves the
  database unread (each of its partitions came in before, marked:
  src/boot_import.janet), its partitions' paths read from their markers.
  Returns {:imported [names] :kept [[name reason]] :skipped [names]
  :failed [[name reason]] :revive [ids]}, each name a partition's scope or
  a file's path, :revive the sessions whose unfinished Rust tasks came in.```
  [store agent-dir &named env cron-store registry skip-db]
  (def cron (or cron-store (cron-store/make-store store)))
  (def report @{:imported @[] :kept @[] :skipped @[] :failed @[] :revive @[]})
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
    # A session's own store: harness/harness_state.json in its artifact dir
    # (session-artifact-dir: <agent dir>/session-artifacts/<id>/ for a root
    # session, under its parent's tree for a sub-agent).
    (def own (peg/match ~(* (any (if-not ,own-harness-tail 1)) ,own-harness-tail) (lease/canonical-session-path path)))
    (def kept
      (cond
        (= (lease/canonical-session-path path) global-harness) (import-harness store doc "" {})
        own (let [id (own 0)
                  prefix (continual/local-prefix id)]
              # The session's own passes' results are its transcript's audit
              # rows (a global pass's is also the agent dir's history file).
              (import-results store prefix
                              (seq [r :in (transcript/rows (or (log/read-stream store (string "jsonl/" id)) []))
                                    :when (and (= (r :type) "custom") (= (r :customType) rust-audit-type))
                                    :let [d (r :data)] :when (dictionary? d)
                                    :let [scopes (distinct (keep |(when (dictionary? $)
                                                                    (get (or (get $ :after) (get $ :before)) :scope))
                                                                 (get d :appliedEdits [])))]
                                    :unless (or (= (d :scope) "global") (and (nil? (d :scope)) (deep= scopes @["global"])))]
                                d)
                              {:scope "local"})
              (import-harness store doc prefix {:scope "local"}))))
    (cond
      (nil? kept) "not a harness store a Janet session reads"
      (empty? kept) nil
      (do (array/push (report :kept) [path (string "not Janet: " (string/join kept ", "))]) nil)))
  (def db (string agent-dir "/agent.db"))
  (def program (agent-db/sqlite3-program (or env {})))
  (def parts (if (and program (not skip-db) (os/stat db))
               (try (agent-db/partitions program db)
                 ([err] (array/push (report :failed) [db (string err)]) @{}))
               @{}))
  # The files a partition replaced, by path: the database's, else (it is
  # not read) those whose partition was marked.
  (def held (if skip-db
              (tabseq [k :in (log/keys-with-prefix store (marker ""))
                       :let [scope (string/slice k (length (marker "")))
                             colon (string/find ":" scope)]
                       :when (and colon (not (string/has-prefix? "/" scope)))]
                (string/slice scope (inc colon)) true)
              @{}))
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
               "runtime-daemon"
               (let [held (import-held store agent-dir (or (decode-text (get-in part [:values "sessions"])) {})
                                       (agent-db/unfinished-tasks program db))]
                 (array/concat (report :revive) (held :revive))
                 (unless (empty? (held :notices))
                   (array/push (report :kept) [scope (string "queued notice turns over the Rust daemon's inbox, with no prompt to run: "
                                                            (string/join (held :notices) ", "))])))
               "runtime-sources" "the Rust runtime daemon's timers (the scheduled jobs are re-armed from their store)"
               "a cache that refills"))))
  # The files whose partition the database does not hold.
  (def files @[[:harness (string agent-dir "/harness/harness_state.json")]
               [:refinements (string agent-dir "/harness/refinement_history.jsonl")]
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
                 # The cross-session passes' results; a line Rust cannot read is skipped, as it is there.
                 :refinements (import-results store "" (keep |(let [[ok r] (protect (json/decode $))] (when ok r))
                                                             (string/split "\n" text))
                                              {})
                 :crashes (import-crashes store (crash-lines text))
                 :cron (do (cron-store/import-state cron (json/decode text)) (cron-store/notify cron)))))))
  # The checkpoints a Rust build recorded (checkpoints/import-rust): each
  # session record log of a Rust shadow store, carried into the session's
  # Janet index once its session is in the store (matched by the log's file
  # name, then by the store its working directory hashes to).
  (def stores (string agent-dir "/checkpoints"))
  (def logs (if (= :directory (os/stat stores :mode))
              (seq [d :in (sort (os/dir stores))
                    :let [sessions (string stores "/" d "/sessions")]
                    :when (and (= 32 (length d)) (os/stat (string stores "/" d "/git/HEAD"))
                               (= :directory (os/stat sessions :mode)))
                    f :in (sort (os/dir sessions))
                    :when (and (string/has-suffix? ".jsonl" f) (not (string/has-suffix? ".repl.jsonl" f)))
                    :let [path (string sessions "/" f)]
                    :unless (log/get-key store (marker path))]
                path)
              @[]))
  (def by-name (tabseq [path :in logs] (last (string/split "/" path)) true))
  (unless (empty? logs)
    (each key (log/keys-with-prefix store "session/")
      (def rec (log/get-key store key))
      (def id (rec :id))
      (when (and (string? id) (string? (rec :cwd)) (string/has-prefix? "/" (rec :cwd))
                 (by-name (last (string/split "/" (checkpoints/rust-session-file "" id)))))
        (def path (checkpoints/rust-session-file (checkpoints/rust-store-dir agent-dir (rec :cwd)) id))
        (when (index-of path logs)
          (bring path (fn [] (checkpoints/import-rust agent-dir (types/make-scope :cwd (rec :cwd) :env (or env {})) id) nil))))))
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
  HarnessState, and each session's own in harness/harness_state.json of
  its artifact dir, `session-artifact-dir`, relative to `base` when under
  it, else under other/) and the crash log (runtime-daemon/session-crashes.jsonl).```
  [store base]
  (def out @[])
  (when-let [jobs (log/get-key store "cron/jobs")]
    (array/push out ["scheduled-jobs.json" (string (json/encode {:jobs (get jobs :jobs []) :dispatches (get jobs :dispatches [])}) "\n")]))
  (when-let [ledger (log/get-key store reuse/ledger-key)]
    (array/push out ["reuse/ledger.json" (string (json/encode ledger) "\n")]))
  # The agent dir's harness store, then each session's own.
  (def sessions (distinct (map |(get (string/split "/" $) 1) (log/keys-with-prefix store "harness-local/"))))
  (defn own-file [id]
    (def locator (get (log/get-key store (string "session/" id)) :locator))
    (def dir (if locator (session-artifact-dir locator id) (string base "/session-artifacts/" id)))
    (string (if (string/has-prefix? (string base "/") dir) (string/slice dir (inc (length base))) (string "other" dir))
            "/harness/harness_state.json"))
  (each [prefix file] [["" "harness/harness_state.json"]
                       ;(map |[(continual/local-prefix $) (own-file $)] sessions)]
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
