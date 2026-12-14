# Saved sessions: their records and transcripts in the agent store, the
# leases that keep two processes from writing one session, and revival.
#
# A transcript is kept as the v3 JSONL lines a Rust install writes
# (src/transcript.janet), byte for byte, in the store's stream
# "jsonl/<id>": a transcript imported from a file exports back as that
# file's bytes, and one written here reads in a Rust build. A session's
# record names its transcript's locator (the file path it has, or would
# have, under <agent dir>/sessions); its lease is taken on that path.
#
# A transcript is the recovery source: a session is rebuilt from it with a
# fresh kernel, and the model is told once that its kernel definitions from
# before are gone.

(import ./log :as log)
(import ./types :as types)
(import ./agent :as agent)
(import ./kernel/worker :as worker)
(import ./continual :as continual)
(import ./reuse :as reuse)
(import ./agent_traces :as agent-traces)
(import ./compaction :as compaction)
(import ./settings :as settings)
(import ./kernel/orphan_journal :as orphans)
(import ./revival :as revival)
(import ./mcp_client :as mcp)
(import ./project_card :as project-card)
(import ./preview_noise :as preview-noise)
(import ./prompt :as prompt)
(import ./checkpoints :as checkpoints)
(import ./branch_summary :as branch-summary)
(import ./engine/cost :as cost)
(import ./lease :as lease)
(import ./transcript :as transcript)
(import ./navigation :as navigation)
(import ./ai/models :as models)
(import ./ai/resolver :as resolver)
(import ./resources :as resources)
(import ./skills :as skills)
(import ./skill_reload :as skill-reload)
(import ./model_prompts :as model-prompts)
(import ./engine/goals :as goals)
(import ./engine/context-edits :as context-edits)
(import ./engine/family :as family)


(def kernel-reset-notice
  "The note a revived session's model gets once."
  "[harness] This session was restored from its transcript with a fresh kernel: definitions from earlier cells are gone; define again what you still need.")

(def lost-programs-notice
  "The note a session gets when programs its ended kernel left running were stopped (a count)."
  "[bash-lost] %d program(s) this session's commands started were still running when its kernel ended; they were stopped, and their output is gone. Run again what you still need.")

# ------------------------------------------------------------------
# Records and transcripts

(defn agent-dir
  "The agent dir a store lives in (the directory of its file)."
  [store]
  (def p (store :path))
  (string/slice p 0 (or (last (string/find-all "/" p)) 0)))

(defn lines "A session's transcript lines, as stored." [store id] (log/read-stream store (string "jsonl/" id)))

(defn transcript-rows "A session's transcript rows." [store id] (transcript/rows (lines store id)))

(defn append-line
  ```Append one transcript line to session `id`. After a last line without
  its newline (a file that did not end in one), the line starts with one, so
  the stored bytes stay the original's followed by the new rows.```
  [store id line]
  (def before (last (lines store id)))
  (log/append store (string "jsonl/" id)
              (if (and before (not (string/has-suffix? "\n" before))) (string "\n" line) line)
              (math/floor (* 1e6 (os/clock :realtime)))))

(defn create
  ```Record a new session and write its transcript header; returns its
  record. :locator defaults to <agent dir>/sessions/<id>.jsonl;
  :parent-session names the transcript it was forked from; :launch is the
  client's launch options (see `open`), kept so every later open of the
  session builds it the same way; :subagent-of names the session whose
  sub-agent it is (a runtime's child session), :rlm-depth its depth in its
  family (0, a root's, by default), which the header carries as the Rust
  build writes it.```
  [store &named cwd model id locator parent-session launch subagent-of rlm-depth]
  (def id (or id (types/new-id "session")))
  (append-line store id (transcript/line {:type "session" :version transcript/format-version :id id
                                          :timestamp (transcript/iso-time (transcript/now-ms)) :cwd cwd
                                          :parentSession parent-session :rlmDepth (or rlm-depth 0)}))
  (log/put-key store (string "session/" id)
               {:id id :cwd cwd :model (or model "faux") :created (os/time) :launch launch :subagentOf subagent-of
                :locator (or locator (string (agent-dir store) "/sessions/" id ".jsonl"))}))

(defn record "A session's record, or nil." [store id] (log/get-key store (string "session/" id)))

(defn modified-us
  ```When session `id`'s transcript was last written, in microseconds since
  the epoch (its file's mtime, in the Rust store's terms): its stream's
  time, else (a stream written before writes kept one) its creation.```
  [store id]
  (or (log/stream-modified store (string "jsonl/" id)) (* 1e6 (get (record store id) :created 0))))

(defn newest-first
  ```Session records `recs` most recently written first, their transcript
  files' names breaking ties: the order pa-core's catalog walks and the
  sessions picker lists (`catalog/scan.rs`).```
  [store recs]
  (def name |(last (string/split "/" (get $ :locator ""))))
  (sort (array/slice recs)
        (fn [a b]
          (def [ma mb] [(modified-us store (a :id)) (modified-us store (b :id))])
          (or (> ma mb) (and (= ma mb) (< (name a) (name b)))))))

(defn list-sessions
  ```Every session record, newest first. A sub-agent's session (one with
  :subagentOf) is listed only with :subagents true: the catalog, the roster
  and a revival walk the roots, and a child is reached through its parent.```
  [store &named subagents]
  (reverse (sort-by |($ :created)
                    (filter |(or subagents (nil? ($ :subagentOf)))
                            (map |(log/get-key store $) (log/keys-with-prefix store "session/"))))))

(defn save-new-messages
  ```Append the session's messages not yet saved as transcript rows under its
  leaf (each message then carries its :entry-id); returns how many were
  written.```
  [store s]
  (def from (get s :saved 0))
  (def msgs (s :messages))
  (def pricing (try (models/find-model (s :model-id)) ([_] nil)))
  (for i from (length msgs)
    (def m (msgs i))
    (def id (transcript/new-entry-id (s :entry-ids)))
    (when-let [row (transcript/message-row m {:id id :parent (s :leaf) :ms (transcript/now-ms)} pricing)]
      (append-line store (s :id) (transcript/line row))
      (put (s :entry-ids) id true)
      (put s :leaf id)
      (put msgs i (struct ;(kvs m) :entry-id id))))
  (put s :saved (length msgs))
  # The engine's state rows: each context edit, and the goal's state when it
  # changed, as custom entries the model's context never holds; an entry
  # with :content is a display-only notice row the user reads, one with
  # :row a row of its own type (a `service_tier_change`).
  (def owed (array/slice (get s :custom-entries [])))
  (when-let [entries (s :custom-entries)] (array/clear entries))
  (when-let [g (s :goal)]
    (def goal-state (goals/persisted g))
    (unless (deep= goal-state (s :goal-saved))
      (array/push owed {:customType goals/custom-type :data goal-state})
      (put s :goal-saved goal-state)))
  (each e owed
    (def id (transcript/new-entry-id (s :entry-ids)))
    (def at (transcript/iso-time (transcript/now-ms)))
    (append-line store (s :id) (transcript/line (cond
                                                  (e :row) (merge (e :row) {:id id :parentId (s :leaf) :timestamp at})
                                                  (e :content)
                                                  {:type "custom_message" :id id :parentId (s :leaf) :timestamp at
                                                   :customType (e :customType) :content (e :content) :display true}
                                                  {:type "custom" :id id :parentId (s :leaf) :timestamp at
                                                   :customType (e :customType) :data (e :data)})))
    (put (s :entry-ids) id true)
    (put s :leaf id))
  (- (length msgs) from))

(defn load-messages
  "A session's conversation: its transcript's branch to the leaf, compaction folded."
  [store id]
  (transcript/context (transcript-rows store id)))

(defn- take-up-branch
  "Point an open session at `leaf` of its transcript `rows`; its messages become that branch's."
  [s rows leaf]
  (put s :leaf leaf)
  (put s :entry-ids (tabseq [r :in rows :when (transcript/entry? r)] (r :id) true))
  (def history (transcript/context rows leaf))
  (array/clear (s :messages))
  (array/concat (s :messages) history)
  (put s :saved (length history))
  history)

(defn navigate
  ```Move an open session's leaf to the entry `target-id` by the navigation
  rules; its conversation becomes that branch. With :summarize the branch it
  leaves (back to the common ancestor) is summarized on the session's model
  (`custom` adds a focus, or replaces the summary's instructions with
  `replace`) into a `branch_summary` entry under the new leaf,
  which becomes the leaf; the call is billed to the session. Returns {:leaf
  :text}, the text handed back to the editor, and :summary when one was
  written.```
  [store s target-id &named summarize custom replace]
  (def rows (transcript-rows store (s :id)))
  (def target (or (find |(= ($ :id) target-id) rows) (errorf "Entry %s not found" target-id)))
  (def point (navigation/navigation-point target))
  (def entries (if summarize (branch-summary/collect rows (s :leaf) target-id) []))
  (if (empty? entries)
    (do (take-up-branch s rows (point :leaf)) point)
    (let [r (branch-summary/generate (agent/session-target s) entries :custom custom :replace replace
                                       :script (s :script))
          model (models/find-model (s :model-id))
          usage (get r :usage {})
          spend (models/cost model usage)
          [input output] [(get usage :input 0) (get usage :output 0)]
          id (transcript/new-entry-id (s :entry-ids))]
      (update (s :usage) :input + input)
      (update (s :usage) :output + output)
      (cost/record (s :meter) spend)
      (append-line store (s :id) (transcript/line
                                   {:type "branch_summary" :id id :parentId (point :leaf)
                                    :timestamp (transcript/iso-time (transcript/now-ms))
                                    :fromId (s :leaf) :summary (r :summary)
                                    :usage {:input input :output output :cacheRead 0 :cacheWrite 0
                                            :totalTokens (+ input output)
                                            :cost {:input 0 :output 0 :cacheRead 0 :cacheWrite 0 :total spend}}
                                    :provider (string (model :provider)) :modelId (model :id)}))
      (take-up-branch s (transcript-rows store (s :id)) id)
      (merge point {:leaf id :summary (r :summary)}))))

(defn rename
  ```Name session `id`: a `session_info` entry under its leaf, as the Rust
  release writes one. `s` is the session when it is open (its leaf moves to
  the new entry); a saved one's leaf is its transcript's. Returns the name.```
  [store id name &opt s]
  (unless (record store id) (errorf "no saved session %s" id))
  (def rows (transcript-rows store id))
  (def taken (if s (s :entry-ids) (tabseq [r :in rows :when (transcript/entry? r)] (r :id) true)))
  (def entry (transcript/new-entry-id taken))
  (append-line store id (transcript/line {:type "session_info" :id entry
                                          :parentId (if s (s :leaf) (transcript/leaf rows))
                                          :timestamp (transcript/iso-time (transcript/now-ms)) :name name}))
  (put taken entry true)
  (when s (put s :leaf entry))
  name)

(defn delete
  ```Delete saved session `id` of agent dir `dir`: its record and its
  transcript. A file still at its locator (a JSONL session the store
  imported and left in place, which would otherwise be read again) goes
  too, as pa-core's stores remove it: a link alone, else to the user's
  trash by the `trash` program when there is one, else unlinked. Raises
  while another process holds its lease (the daemon closes a session it
  holds first). Returns how the file went: :trash, :unlink, or nil (none).```
  [store dir id]
  (def rec (or (record store id) (errorf "no saved session %s" id)))
  (lease/release (lease/acquire dir (rec :locator) id))
  (log/delete-key store (string "session/" id))
  (log/drop-stream store (string "jsonl/" id))
  (when-let [c (store :catalog)] (put (c :folds) id nil))
  (def path (rec :locator))
  (cond
    (nil? (os/lstat path)) nil
    (= :link (os/lstat path :mode)) (do (os/rm path) :unlink)
    (let [null (os/open "/dev/null" :rw)
          [ok code] (protect (os/proc-wait (os/spawn ["trash" "--" path] :p {:in null :out null :err null})))]
      (:close null)
      (and ok (or (zero? code) (nil? (os/lstat path)))))
    :trash
    (do (os/rm path) :unlink)))

(defn fork-transcript
  ```A new session `new-id` holding the branch of session `id` up to a fork
  point: with :entry-id, by the fork rules (`position` "at" keeps the entry;
  otherwise the fork is before that user message, whose text is handed
  back); without, the whole branch to the leaf. Rows are copied as their
  lines. Returns {:id :selected-text}.```
  [store id new-id &named entry-id position]
  (def rec (or (record store id) (errorf "no saved session %s" id)))
  (def all-lines (lines store id))
  (def parsed (map transcript/parse-row all-lines))
  (def rows (filter truthy? parsed))
  (def point (if entry-id
               (navigation/fork-point (find |(= ($ :id) entry-id) rows) position)
               {:leaf (transcript/leaf rows)}))
  (def kept (tabseq [r :in (transcript/branch rows (point :leaf))] (r :id) true))
  (create store :cwd (rec :cwd) :model (rec :model) :id new-id :parent-session (rec :locator))
  (eachp [i row] parsed
    (when (and row (kept (get row :id)) (not= (row :type) "session"))
      (append-line store new-id (string (string/trimr (all-lines i) "\r\n") "\n"))))
  {:id new-id :selected-text (point :selected-text)})

(defn fork-in-place
  ```Session `id` goes on from its branch up to a fork point (the rules of
  fork-transcript), under its own id (pa_core::session::replacement): its
  whole transcript is kept as saved session `archive-id`, which the new
  transcript names as its parent, and `id`'s transcript is rewritten to the
  branch. Close the open session first and open it again after. Returns
  {:archive :selected-text}.```
  [store id archive-id entry-id position]
  (def rec (or (record store id) (errorf "no saved session %s" id)))
  (def all-lines (lines store id))
  (def parsed (map transcript/parse-row all-lines))
  (def rows (filter truthy? parsed))
  (def point (navigation/fork-point (find |(= ($ :id) entry-id) rows) position))
  (def kept (tabseq [r :in (transcript/branch rows (point :leaf))] (r :id) true))
  (def archive (create store :cwd (rec :cwd) :model (rec :model) :id archive-id
                       :parent-session (get (find |(= (get $ :type) "session") rows) :parentSession)))
  (def line-of |(string (string/trimr (all-lines $) "\r\n") "\n"))
  (eachp [i row] parsed
    (unless (= (get row :type) "session") (append-line store archive-id (line-of i))))
  (log/drop-stream store (string "jsonl/" id))
  (append-line store id (transcript/line {:type "session" :version transcript/format-version :id id
                                          :timestamp (transcript/iso-time (transcript/now-ms)) :cwd (rec :cwd)
                                          :parentSession (archive :locator)}))
  (eachp [i row] parsed
    (when (and row (kept (get row :id)) (not= (row :type) "session")) (append-line store id (line-of i))))
  (when-let [c (store :catalog)] (put (c :folds) id nil))
  {:archive archive-id :selected-text (point :selected-text)})

(defn import-in-place
  ```Session `id` goes on from transcript lines `imported` (a JSONL file's,
  its own header left out) in working directory `cwd`, under its own id
  (pa_core::session::replacement's import): its whole transcript is kept as
  saved session `archive-id`. Close the open session first and open it again
  after. Returns `archive-id`.```
  [store id archive-id imported cwd]
  (def rec (or (record store id) (errorf "no saved session %s" id)))
  (def all-lines (lines store id))
  (create store :cwd (rec :cwd) :model (rec :model) :id archive-id
          :parent-session (get (transcript/header (transcript/rows all-lines)) :parentSession))
  (each line all-lines
    (unless (= "session" (get (transcript/parse-row line) :type))
      (append-line store archive-id (string (string/trimr line "\r\n") "\n"))))
  (log/drop-stream store (string "jsonl/" id))
  (append-line store id (transcript/line {:type "session" :version transcript/format-version :id id
                                          :timestamp (transcript/iso-time (transcript/now-ms)) :cwd cwd}))
  (each line imported
    (when-let [row (transcript/parse-row line)]
      (unless (= (row :type) "session") (append-line store id (string (string/trimr line "\r\n") "\n")))))
  (log/put-key store (string "session/" id) (merge rec {:cwd cwd}))
  (when-let [c (store :catalog)] (put (c :folds) id nil))
  archive-id)

# ------------------------------------------------------------------
# History

(defn- snippet [text i n]
  (def start (max 0 (- i 80)))
  (string (if (pos? start) "…" "") (string/slice text start (min (length text) (+ i n 120)))))

(defn search-history
  ```Past sessions' messages containing `query` (case ignored), newest
  session first: [{:session :index :role :snippet} ...], at most `limit`.```
  [store query &opt limit]
  (def q (string/ascii-lower query))
  (def out @[])
  (each rec (list-sessions store)
    (eachp [i m] (load-messages store (rec :id))
      (def text (get m :text ""))
      (when-let [at (and (< (length out) (or limit 20)) (string/find q (string/ascii-lower text)))]
        (array/push out {:session (rec :id) :index i :role (m :role) :snippet (snippet text at (length q))}))))
  out)

(defn- history-call [store call p]
  (case call
    "history.read"
    (if (p :search)
      (search-history store (p :search) (p :limit))
      (let [msgs (load-messages store (or (p :session) (errorf "history-read: give a session id or :search")))]
        (map |{:role ($ :role) :text ($ :text)} (slice msgs (max 0 (- (length msgs) (or (p :limit) 50)))))))
    :unhandled))

# ------------------------------------------------------------------
# Opening, running and reviving

(def rlm-depth-type
  "The custom row that keeps a chat override of a session's sub-agent depth bound (pa-core's `rlm_max_depth_state`)."
  "rlm_max_depth_state")

(defn open
  ```Open a saved session (creating it when :create is set) under its lease:
  a fresh kernel, the transcript's messages, the stored skills loaded, and
  the kernel-reset notice when it had history. Options as agent/open-session,
  plus :dir (the agent dir), :env, :script. A session whose record names no
  model, or one whose provider this build does not know, runs on :model,
  else the settings' default. :launch is a new session's launch
  options (the CLI's flags; kept in its record): :profile, :system-prompt,
  :append-prompt (texts or files), :skill-paths, :prompt-paths, :no-skills,
  :no-prompt-templates, :no-context-files, and for its first open
  :thinking, :autonomous (src/autonomous.janet's configuration), :goal and
  :goal-token-budget; :model-entry (a custom model the launch built, added
  to the catalog at each open), :scoped-models (the runtime's cycle list),
  :credential-pin (the named credential its provider's requests use) and
  :session-dir (its transcript's locator directory). :kept-nowhere marks a session a run keeps no trace of
  (--no-session): it takes no lease, records no workspace checkpoints and
  has no harness store of its own unless :own-harness (a sub-agent, whose
  transcript the runtime keeps).
  :parent-session (a new session's) is the locator its header names as its parent.```
  [store id opts]
  (def known (record store id))
  (def launch (or (get known :launch) (opts :launch) {}))
  (def conf (settings/load (opts :dir) (if known (known :cwd) (opts :cwd)) :profile (launch :profile)))
  (settings/register-models conf)
  (when-let [entry (launch :model-entry)] (models/adopt entry))
  # A new session whose settings' default model this build cannot find
  # starts on the built-in default and says so (Rust's startup chain and its
  # `modelFallbackMessage`); a model the client named is never replaced.
  (def missing-default (when (and (not known) (opts :create) (nil? (opts :model)) (conf :defaultModel)
                                  (nil? (try (models/find-model (conf :defaultModel)) ([_] nil))))
                         (conf :defaultModel)))
  (def rec (or known
               (if (opts :create)
                 (create store :cwd (opts :cwd) :id id :launch (opts :launch) :subagent-of (opts :subagent-of)
                         :parent-session (opts :parent-session) :rlm-depth (opts :depth)
                         :locator (when-let [d (launch :session-dir)] (string d "/" id ".jsonl"))
                         :model (settings/assert-model-allowed conf (if missing-default
                                                                      (settings/session-defaults :defaultModel)
                                                                      (or (opts :model) (conf :defaultModel)))))
                 (errorf "no saved session %s" id))))
  # A replacement (session.fork_entry) hands over the lease it kept held; a
  # --no-session session takes none (its transcript is nowhere to share).
  (def held (or (opts :lease) (unless (opts :kept-nowhere) (lease/acquire (opts :dir) (rec :locator) id))))
  # Programs an ended kernel of this session left running are stopped first.
  (def journal (orphans/journal-path (opts :dir) id))
  (def reaped (orphans/reap journal))
  (def scope (types/make-scope :cwd (rec :cwd) :env (get opts :env {}) :session-id id :profile (launch :profile)
                               :log (opts :log)))
  # A lifetime that ended under a turn (:interrupted-end, src/revival.janet)
  # left calls without a result: each is answered once, before the session
  # adopts the transcript (a call that only read files by running it again);
  # :reaped-extra counts programs stopped for it elsewhere (a Rust daemon's
  # journal, at the import).
  # The interrupted turn's trust is not known here, so a read is run again
  # only where an untrusted turn's would be admitted, under the session's
  # own reach (pa-runtime's host: `TrustGate::untrusted` of its cwd).
  (when-let [end (opts :interrupted-end)]
    (def rows (transcript-rows store id))
    (def taken (tabseq [r :in rows :when (transcript/entry? r)] (r :id) true))
    (var parent (transcript/leaf rows))
    (each result (first (revival/interrupted-call-results (transcript/branch rows) end (+ (length reaped) (get opts :reaped-extra 0)) (transcript/now-ms)
                                                       :rerun (revival/read-only-rerun
                                                                scope (merge {:cwd (rec :cwd)} (or (opts :policy) {})
                                                                             {:trust :untrusted}))))
      (def entry-id (transcript/new-entry-id taken))
      (put taken entry-id true)
      (append-line store id (transcript/line {:type "message" :id entry-id :parentId parent
                                              :timestamp (transcript/iso-time (result :timestamp)) :message result}))
      (set parent entry-id)))
  # MCP servers open on first use; the catalog names their tools before then.
  (def servers (mcp/manager scope (conf :mcpServers) :agent-dir (opts :dir) :open (opts :mcp-open)
                            :login-ui (opts :mcp-login-ui) :refresh (opts :mcp-refresh) :pool (opts :mcp-pool)
                            :read-servers |((settings/load (opts :dir) (rec :cwd)) :mcpServers)))
  (when-let [client (opts :client-mcp)] (mcp/set-client-servers servers (client :owner) (client :servers)))
  # A model the catalog lacks (one an imported Rust transcript names) runs
  # on its provider's template, as Rust rebuilds an unlisted id
  # (resolver/fallback-model, added to the catalog); one whose provider has
  # no template either runs on :model, else the settings' default.
  (def model-id (or (when-let [m (rec :model)]
                      (if (try (models/find-model m) ([_] nil))
                        m
                        (when-let [slash (string/find "/" m)
                                   built (resolver/fallback-model (string/slice m 0 slash) (string/slice m (inc slash))
                                                                  models/catalog)]
                          (models/adopt built))))
                    (opts :model) (conf :defaultModel)))
  # What the session reads from disk, as it opens and as `(session-info "reload")` asks again.
  (defn read-resources []
    (resources/load (settings/open (opts :dir) :cwd (rec :cwd) :profile (launch :profile))
                    :home (get (get opts :env {}) "HOME" "") :env (get opts :env {})
                    :system-prompt (launch :system-prompt) :append-prompt (launch :append-prompt)
                    :skill-paths (launch :skill-paths) :prompt-paths (launch :prompt-paths)
                    :no-skills (launch :no-skills) :no-prompt-templates (launch :no-prompt-templates)
                    :no-context-files (launch :no-context-files)))
  (def res (read-resources))
  (def extras (model-prompts/resolve model-id (opts :dir)))
  # The card the last refresh stored, read under a short budget; this
  # session's refresh is for the next one.
  (def card (project-card/load (project-card/card (rec :cwd) (opts :dir))))
  (project-card/refresh card (get (get opts :env {}) "HOME"))
  (def mcp-docs (conf :mcpPromptDocs))
  # The reuse ledger hears what this session does with the harness entries:
  # the skills its kernel loads and the prompt notes its system prompt
  # carries are offered now, the memories and refinements a delivered digest
  # lists when it is delivered (src/engine/turn.janet).
  (defn note-reuse [event keys]
    (if (= event :forget)
      (reuse/forget store keys)
      (reuse/record store event keys id (rec :cwd))))
  (reuse/import-file store (string (opts :dir) "/reuse/ledger.json"))
  # The session's own harness entries; a session kept nowhere has none.
  (def local (when (or (not (opts :kept-nowhere)) (opts :own-harness)) (continual/local-prefix id)))
  (note-reuse :offered [;(log/keys-with-prefix store "harness/skill/") ;(log/keys-with-prefix store "harness/prompt/")])
  # The disk skills the prompt lists are offered too, and marked with what
  # the ledger knows of them; a shipped skill is not tracked.
  (def tracked-skills (filter |(and (not ($ :disable-model-invocation)) (not= "builtin" ($ :source))) (res :skills)))
  (def skill-standings
    (tabseq [skill :in tracked-skills
             :let [record (reuse/record-of store (string "skill/" (skill :name)))]
             :when record]
      (skill :name) (reuse/standing record)))
  (note-reuse :offered (map |(string "skill/" ($ :name)) tracked-skills))
  (def s (agent/open-session
           (merge {:auto-compact (conf :autoCompaction) :compact-threshold (conf :compactionThreshold)
                   :compact-keep-tokens (conf :compactionKeepTokens) :cell-timeout (conf :cellTimeout)
                   :compact-reserve-tokens (get-in conf [:compaction :reserveTokens])
                   :compact-native (get-in conf [:compaction :native])
                   :compact-strategy (get-in conf [:compaction :strategy])
                   :compact-background-percent (settings/compaction-background-percent {:merged conf})
                   :context-thinning (conf :contextThinning)
                   :cache-warming (conf :cacheWarming) :cache-retention (conf :cacheRetention)
                   :transport (conf :transport) :gemini-explicit-cache (conf :geminiExplicitCache)
                   # The project's learned noise, read under a short budget at the start.
                   :preview-noise (when (opts :dir) (preview-noise/load (preview-noise/for-project (opts :dir) (rec :cwd))))
                   :images-max-in-context (get-in conf [:images :maxInContext])
                   :auxiliary-model (conf :auxiliaryModel) :agent-dir (opts :dir)
                   :model-allowlist (conf :model-allowlist)
                   :max-steps (conf :maxSteps) :step-budget (conf :kernelCellStepBudget)
                   :todo-eager (conf :todoEager) :todo-reminders-max (conf :todoRemindersMax)
                   :auto-refine (conf :autoRefine)
                   # The switch is read live: a pass checks it as it starts and as it commits.
                   :refinements-enabled |(settings/get-setting (settings/open (opts :dir) :cwd (rec :cwd)
                                                                              :profile (launch :profile))
                                                               "harnessRefinements")
                   # A tier the settings name is the session's preference.
                   :service-tier (when (conf :defaultServiceTier) (settings/service-tier {:merged conf}))
                   :orphan-journal journal :persistent-home (string (opts :dir) "/persistent-shells")
                   :edit-check-dir (string (opts :dir) "/edit-checks")
                   # What the kernel's tools did, heard beside the turn: the
                   # project card learns its commands; the reuse ledger a read
                   # of a tracked skill's file (a use) and a new skill's
                   # SKILL.md under a skills/ directory (its creation).
                   :on-notice (fn [name payload]
                                (case name
                                  "bash.command" (project-card/learn card (payload :command))
                                  "fs.read" (let [path (payload :path)
                                                  real (or (try (os/realpath path) ([_] nil)) path)
                                                  used (filter |(index-of ($ :file) [path real]) tracked-skills)]
                                              (unless (empty? used)
                                                (ev/spawn (note-reuse :used (map |(string "skill/" ($ :name)) used)))))
                                  "fs.write" (let [parts (string/split "/" (payload :path))]
                                               (when (and (>= (length parts) 3) (= "SKILL.md" (last parts))
                                                          (= "skills" (get parts (- (length parts) 3))))
                                                 (ev/spawn (note-reuse :created-if-unknown
                                                                       [(string "skill/" (get parts (- (length parts) 2)))]))))
                                  nil))
                   :shell (settings/shell-choice (opts :dir))
                   :cost-limits (settings/cost-limits (opts :dir))
                   :read-cost-limits |(settings/cost-limits (opts :dir)) :day-ledger (opts :day-ledger)
                   # A new session's autonomous run; a reopened one runs as its settings say.
                   :autonomous (unless known (launch :autonomous))}
                  opts {:scope scope :model model-id
                        :spill-dir (string (opts :dir) "/spill/" id)
                        :auth-file (string (opts :dir) "/auth.json")
                        :harness-store store :harness-local local :harness-note note-reuse
                        :host-handler (fn [call payload]
                                        (var r (continual/handle store call payload note-reuse id local))
                                        (when (= r :unhandled) (set r (mcp/handle servers call payload)))
                                        (when (= r :unhandled) (set r (checkpoints/handle (opts :dir) scope call payload)))
                                        (when (= r :unhandled) (set r (history-call store call payload)))
                                        # Host calls the runtime serves (the daemon's scheduled jobs).
                                        (when (and (= r :unhandled) (opts :runtime-host-call))
                                          (set r ((opts :runtime-host-call) call payload)))
                                        # Without a runtime nobody can answer a question.
                                        (when (and (= r :unhandled) (= call "user.ask"))
                                          (set r {:status "no_user"}))
                                        (if (= r :unhandled) (errorf "unknown host call %s" call) r))
                        :kernel-extra (merge (get opts :kernel-extra {}) {:mcp-kept (mcp/kept servers)})
                        :mcp-prompt (mcp/prompt-section servers mcp-docs)
                        :reload |(skill-reload/reload $ read-resources)
                        :before-cell (fn [] {:mcp (mcp/between-cells servers)})
                        :child-extra (fn [] {:kernel-extra {:mcp-kept (tuple/slice (servers :changes))
                                                            :mcp-lines-from (mcp/lines-end servers)}
                                             :mcp-prompt (mcp/prompt-section servers mcp-docs)
                                             :before-cell (fn [] {:mcp (mcp/between-cells servers)})})
                        :project-card (project-card/render card (string (opts :dir) "/spill/" id))
                        :host (prompt/current-host)
                        :skills (map |($ :name) (continual/entries store "skill" local))
                        :notes (map |($ :text) (continual/entries store "prompt" local))
                        :disk-skills (res :skills) :skill-standings skill-standings
                        :context-files (res :context-files)
                        :custom-prompt (res :system-prompt) :append-prompt (res :append-prompt)
                        :model-extras (extras :extras)
                        :harness-state |(continual/merged store local)})))
  (put s :id id)
  (when missing-default
    (def running (models/find-model (rec :model)))
    (put s :model-fallback-message
         (string "Default model " (if-let [p (conf :defaultProvider)] (string p "/") "") missing-default
                 " is not available. Using " (running :provider) "/" (running :id))))
  # A turn's rows are saved as it goes (its prompt and each model message,
  # at each step's context-usage event), so a daemon that dies under it
  # leaves the evidence revival reads (src/revival.janet).
  (def emit (s :on-event))
  (put s :on-event (fn [e]
                     # A refinement's notice commits between turns: it is saved as it lands.
                     (when (index-of (e :type) [:context-usage :refinement]) (save-new-messages store s))
                     (emit e)))
  (put s :lease held)
  # A launch's --api-key (provider -> key): held in memory, never stored.
  (put s :key-overrides (when-let [o (opts :key-overrides)] (tabseq [[p k] :pairs o] (string p) k)))
  (put s :credential-pin (launch :credential-pin))
  (put s :mcp servers)
  (put s :mcp-prompt-docs mcp-docs)
  # The configured servers open and list in the background: nothing waits on
  # it, and a cell that reaches a server first joins its open.
  (put s :mcp-settle (ev/go (fn [] (protect (mcp/settle servers))) nil (ev/chan 1)))
  (put s :checkpoints (when (and (conf :checkpoints) (not (opts :kept-nowhere))) (opts :dir)))
  (put s :on-compact
       (fn [cut summary carried native]
         (save-new-messages store s)
         (def msgs (s :messages))
         (def id-of (transcript/new-entry-id (s :entry-ids)))
         (append-line store id (transcript/line
                                 {:type "compaction" :id id-of :parentId (s :leaf)
                                  :timestamp (transcript/iso-time (transcript/now-ms)) :summary summary
                                  :firstKeptEntryId ((msgs cut) :entry-id)
                                  :tokensBefore (compaction/estimate-tokens msgs (s :system))
                                  :details {:carried carried}
                                  # The provider's own compaction (pa-types
                                  # `CompactionEntry::native`), replayed after a reopen too.
                                  :native (when native
                                            (merge {:format (native :format) :provider (native :provider)
                                                    :api (native :api) :model (native :model) :payload (native :payload)}
                                                   (if (empty? (get native :companion "")) {} {:companion (native :companion)})))}))
         (put (s :entry-ids) id-of true)
         (put s :leaf id-of)
         # The compacted conversation is cut + 1 shorter, and all of it is saved.
         (put s :saved (inc (- (length msgs) cut)))))
  (put s :skill-loads (array/concat (continual/load-skills store (s :kernel) local)
                                    # Each Janet-source skill on disk, evaluated in the kernel.
                                    (skill-reload/load-sources s (res :skills))))
  (put s :prompt-templates (res :prompts))
  (put s :disk-skills (res :skills))
  (put s :note-reuse note-reuse)
  (unless (empty? (extras :errors))
    (put s :model-prompt-errors (extras :errors))
    ((s :on-event) {:type :notify :text (model-prompts/error-text (extras :errors))})
    # The transcript keeps it as a display-only row, saved with the session's next rows.
    (array/push (s :custom-entries) {:customType model-prompts/error-custom-type
                                     :content (model-prompts/error-text (extras :errors))}))
  # A new session's reasoning level and goal, as its launch asked.
  (unless known
    (when-let [level (launch :thinking)]
      (put s :thinking-level (unless (= level "off") (keyword level))))
    (when-let [objective (launch :goal)]
      (goals/start (s :goal) objective :token-budget (launch :goal-token-budget))))
  (def rows (transcript-rows store id))
  # The sub-agent depth bound and where it comes from (pa-core's
  # resolve_rlm_max_depth): a chat override (the newest rlm-depth-type row),
  # the parent's (a child's :max-depth), the `rlmMaxDepth` setting, the
  # launch environment's RLM_MAX_DEPTH (1 or more), else the default.
  (def chat-depth (get-in (last (filter |(and (= ($ :type) "custom") (= ($ :customType) rlm-depth-type)) rows))
                          [:data :maxDepth]))
  (def env-depth (when-let [n (scan-number (get (get opts :env {}) "RLM_MAX_DEPTH" ""))]
                   (when (and (nat? n) (>= n 1)) n)))
  (def [bound source] (cond
                        (nat? chat-depth) [chat-depth "chat"]
                        (opts :max-depth) [(opts :max-depth) "inherited"]
                        (conf :rlmMaxDepth) [(conf :rlmMaxDepth) "global"]
                        env-depth [env-depth "env"]
                        [family/max-depth "default"]))
  (put (s :family) :max-depth bound)
  (put s :depth-source source)
  (def history (take-up-branch s rows (transcript/leaf rows)))
  # The branch's context edits and its last goal state carry over a revival.
  # So does its service tier preference: the newest `service_tier_change`
  # row (an explicit null is no preference), over the settings' default.
  (each r (transcript/branch rows (s :leaf))
    (cond
      (= (r :type) "service_tier_change") (put s :service-tier (unless (= :null (r :serviceTier)) (r :serviceTier)))
      (not= (r :type) "custom") nil
      (= (r :customType) context-edits/custom-type) (context-edits/adopt (s :context-edits) (get r :data {}))
      (= (r :customType) goals/custom-type) (goals/adopt (s :goal) (get r :data {}))))
  (put s :goal-saved (goals/persisted (s :goal)))
  # What the last compaction carried, for the next one to merge.
  (when-let [c (last (filter |(= ($ :type) "compaction") (transcript/branch rows (s :leaf))))]
    (put s :carried (get-in c [:details :carried])))
  (unless (empty? history)
    # A harness row (Rust's `ipython_state_restored` custom message), never a
    # user message the fork selector or a tree move offers.
    (array/push (s :messages) {:role :user :text kernel-reset-notice :custom "ipython_state_restored"
                               :display true :details {:restored false}}))
  (unless (empty? reaped)
    (array/push (s :messages) {:role :user :text (string/format lost-programs-notice (length reaped))}))
  s)

(defn refresh-mcp-prompt
  ```Rebuild an open session's system prompt with its MCP servers as they are
  now (a client's servers changed): the next request names them.```
  [s]
  (agent/rebuild-prompt s {:mcp (mcp/prompt-section (s :mcp) (s :mcp-prompt-docs))}))

(defn turn
  ```Run a user turn and save the transcript (also when the turn fails).
  With :trust :untrusted the turn's calls pass the trust gate's untrusted
  set (src/kernel/policy.janet); the session's own policy returns after it.
  :images are the prompt's attachments ({:data :mime}).```
  [store s given &named trust images]
  # A `/skill:name` input becomes the skill's block (a use of it), then a
  # `/template` input its template's text; an untrusted event's text is
  # wrapped already, so it never expands.
  (def [skill-text used] (skills/expand-skill-command given (get s :disk-skills [])))
  (when (and used (not= "builtin" (used :source)))
    ((s :note-reuse) :used [(string "skill/" (used :name))]))
  (def text (skills/expand-prompt-template skill-text (get s :prompt-templates [])))
  # The workspace is recorded before the turn (under the turn's first
  # entry) and as it settled (under its new leaf), so a tree move can rewind
  # the files with the conversation. A workspace that cannot be recorded
  # still runs its turn.
  (def dir (s :checkpoints))
  # The entries the conversation held before the turn: its prompt is the
  # first one past them, wherever a compaction inside the turn moved it.
  (def known (tabseq [m :in (s :messages) :when (m :entry-id)] (m :entry-id) true))
  (def from-leaf (s :leaf))
  (def label (string/slice text 0 (min 60 (length text))))
  (defn guarded [f]
    (try (f) ([err] (types/scope-log (s :scope) :warn "checkpoint not recorded" {:error (string err)}) nil)))
  (def before (when dir (guarded |(checkpoints/record dir (s :scope) (string "before: " label)))))
  # The saved rows are offered to trace delivery, which never holds the turn.
  (def result
    (defer (do (save-new-messages store s) (agent-traces/note store (s :id) (s :scope)))
      (if (= (keyword trust) :untrusted)
        (do
          (worker/kernel-set-trust (s :kernel) :untrusted)
          (put s :turn-trust :untrusted)
          (defer (do (put s :turn-trust nil)
                   (when (get-in s [:kernel :open]) (worker/kernel-set-trust (s :kernel) nil)))
            (agent/run-turn s text images)))
        (agent/run-turn s text images))))
  # A turn that ended (not one aborted or failed: the next turn's record
  # holds what it left) is noted in the checkpoint index.
  (when (and before (not= from-leaf (s :leaf)))
    (guarded (fn []
               (when-let [opening (find |(and ($ :entry-id) (not (known ($ :entry-id))) (= ($ :role) :user) (= ($ :text) text))
                                        (s :messages))]
                 (checkpoints/note-entry dir (s :scope) (s :id) (opening :entry-id) before))
               (checkpoints/note-entry dir (s :scope) (s :id) (s :leaf)
                                       (checkpoints/record dir (s :scope) (string "after: " label))))))
  result)

(defn close
  ```Close a session's kernel, its MCP servers, and release its lease, unless
  :keep-lease (a replacement opens the session again under it: open's :lease).```
  [s &named keep-lease]
  (agent/close-session s)
  (mcp/close (s :mcp))
  (ev/cancel (s :mcp-settle) "session closed")
  (when-let [held (s :lease)]
    (unless keep-lease (lease/release held))))
