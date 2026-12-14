# The wire: newline-delimited JSON requests, responses and events, the
# method table every transport shares, and the two stdio modes.
#
#   request   {"id":1,"method":"session.prompt","params":{...}}
#   response  {"id":1,"result":...}  or  {"id":1,"error":"..."}
#   event     {"event":"agent/s1/stream","seq":0,"data":{...}}
#
# `--mode rpc` speaks this on stdin/stdout to an in-process runtime;
# `--mode acp` speaks the Agent Client Protocol (JSON-RPC 2.0) instead.

(import ../std/json :as json)
(import ../std/http :as http)
(import ./runtime :as runtime)
(import ./bus :as bus)
(import ./schedules :as schedules)
(import ./wire :as wire)
(import ./snapshot :as snapshot)
(import ./switch_commands :as switch-commands)
(import ./kernel_activity :as kernel-activity)
(import ./interaction :as interaction)
(import ./side_runs :as side-runs)
(import ./subagents :as subagents)
(import ./agent_commands :as agent-commands)
(import ./traces_commands :as traces-commands)
(import ./tree_commands :as tree-commands)
(import ./agent_controls :as agent-controls)
(import ./user_bash :as user-bash)
(import ./context_breakdown :as context-breakdown)
(import ./session_exports :as session-exports)
(import ./mcp_commands :as mcp-commands)
(import ./session_commands :as session-commands)
(import ./saved_list :as saved-list)
(import ./legacy_restore :as legacy-restore)
(import ../usage_report :as usage-report)
(import ../transcript :as transcript)
(import ../session :as session)
(import ../auth :as auth)
(import ../ai/models :as models)
(import ../ai/admission :as admission)
(import ../types :as types)
(import ../events :as events)
(import ../boot_import :as boot-import)

# ------------------------------------------------------------------
# Line framing

(defn line-reader
  "A function returning the next line from a stream (nil at end)."
  [stream]
  (def r (http/reader (http/stream-conn stream)))
  (fn [] (http/read-line r (* 64 1024 1024))))

(defn write-json
  "Write one JSON value as a line."
  [stream value]
  (ev/write stream (string (json/encode value) "\n")))

# ------------------------------------------------------------------
# Methods

(defn- need [params k]
  (def v (get params k))
  (when (nil? v) (errorf "missing parameter %s" k))
  v)

(def methods
  "Method name -> (fn [rt conn params] result)."
  @{"session.create"
    (fn [rt conn p]
      (def id (or (p :id) (string "session_" (string/join (map |(string/format "%02x" $) (os/cryptorand 8))))))
      # An id the client chose may name a session the boot import brings in.
      (when (p :id) (boot-import/await (rt :boot-import) id))
      # `parent` (a session id): the new session's header names that
      # session's transcript as its parent (the agents view's scoped new key).
      (def parent-session (when-let [pid (p :parent)]
                            (get (or (session/record (rt :store) pid) (errorf "no session %s" pid)) :locator)))
      # `credential` (a named credential's id or label, the model picker's
      # account for new sessions) and a launch's `profile` (the TUI's
      # /profile) pin the new session: the profile's mapping for the model's
      # provider, else the credential (pa-core `new_session_pin`).
      (def profile (get-in p [:launch :profile]))
      (def launch (if (or profile (p :credential))
                    (merge (or (p :launch) {})
                           {:credential-pin (auth/new-session-pin (rt :dir) :profile profile :credential (p :credential)
                                                                  :provider (when-let [m (try (models/find-model (p :model)) ([_] nil))]
                                                                              (string (m :provider))))})
                    (p :launch)))
      (runtime/open-session rt id {:create true :cwd (need p :cwd) :model (p :model) :launch launch
                                   :parent-session parent-session
                                   :key-overrides (p :keyOverrides)
                                   :env (get p :env {}) :script (when (p :script) (array ;(p :script)))})
      {:id id})
    "session.open"
    (fn [rt conn p]
      # A session the boot import brings in or revives opens after it (src/boot_import.janet).
      (boot-import/await (rt :boot-import) (need p :id))
      (runtime/open-session rt (need p :id) {:env (get p :env {})
                                             :script (when (p :script) (array ;(p :script)))})
      {:id (p :id)})
    "session.prompt" (fn [rt conn p] (runtime/prompt rt (need p :id) (need p :text) (p :kind) :images (p :images)))
    "session.abort" (fn [rt conn p] (runtime/abort rt (need p :id)) true)
    "session.resume" (fn [rt conn p] (runtime/resume rt (need p :id)))
    "session.abort_and_send_queued" (fn [rt conn p] (runtime/abort-and-send-queued rt (need p :id)))
    "session.withdraw" (fn [rt conn p] (runtime/withdraw rt (need p :id)))
    "session.restore_input" (fn [rt conn p] (runtime/restore-input rt (need p :id) (need p :messages)))
    "session.messages" (fn [rt conn p] (runtime/messages rt (need p :id)))
    "session.stop" (fn [rt conn p] (schedules/stop-on-purpose rt (need p :id) (p :rlmCloseReason)))
    "sessions.list" (fn [rt conn p]
                      (boot-import/await (rt :boot-import) :transcripts)
                      (if (= (p :shape) "saved") (saved-list/saved-list rt p) (runtime/list-sessions rt)))
    "task.get" (fn [rt conn p] (runtime/task rt (need p :id)))
    "task.wait" (fn [rt conn p] (runtime/wait-task rt (need p :id) (p :timeout)))
    "session.set_model" (fn [rt conn p] (runtime/set-model rt (need p :id) (need p :model)))
    "session.set_mcp_servers"
    (fn [rt conn p] (runtime/set-mcp-servers rt (need p :id) (p :owner) (get p :servers [])))
    # With entryId, the copy ends at that entry (position "at" keeps it; else
    # it is before that user message, whose text comes back as selectedText).
    "session.fork" (fn [rt conn p]
                     (boot-import/await (rt :boot-import) (need p :id))
                     (def f (runtime/fork rt (need p :id) (p :new_id) :entry-id (p :entryId) :position (p :position)))
                     (runtime/open-session rt (f :id) {:env (get p :env {})})
                     {:id (f :id) :selectedText (f :selected-text)})
    "session.children" (fn [rt conn p] (runtime/children rt (need p :id)))
    "session.usage" (fn [rt conn p] (runtime/usage rt (need p :id)))
    "session.compact" (fn [rt conn p] (or (runtime/compact rt (need p :id) (p :focus)) {:replaced 0}))
    "session.abort_compaction" (fn [rt conn p] {:aborted (truthy? (runtime/abort-compaction rt (need p :id)))})
    "session.autonomous" (fn [rt conn p] (runtime/autonomous-command rt (need p :id) (p :args)))
    "session.checkpoints" (fn [rt conn p] (runtime/checkpoint-list rt (need p :id)))
    "session.restore" (fn [rt conn p] (runtime/checkpoint-restore rt (need p :id) (need p :checkpoint)))
    "crashes.list" (fn [rt conn p] (runtime/crashes rt))
    "session.queue" (fn [rt conn p] (runtime/queue-view rt (need p :id)))
    "session.mutate_queued_message"
    (fn [rt conn p] {:status (runtime/edit-queued rt (need p :id) (need p :list) (need p :index) (need p :expected)
                                                  (get p :edit {:action "delete"}))})
    # The /usage page: every saved session's spend and the plan quota cards.
    "usage" (fn [rt conn p]
              (def now (transcript/now-ms))
              {:spend (usage-report/spend-history (rt :store) now)
               # The quota cards, with this process's request pacing (its
               # sessions' requests are admitted here).
               :quotas (merge (usage-report/quota-report (rt :dir) (types/make-scope :cwd (rt :dir) :env (rt :launch-env))
                                                         now :refresh (p :refresh))
                              {:pacing (admission/pacing admission/local-pool)})})})

# /session, /export and /share's reads of an open session.
(merge-into methods session-exports/methods)
(merge-into methods schedules/methods wire/methods snapshot/methods switch-commands/methods kernel-activity/methods
            interaction/methods side-runs/methods subagents/methods)
(merge-into methods agent-commands/methods events/methods traces-commands/methods)
(merge-into methods tree-commands/methods agent-controls/methods user-bash/methods context-breakdown/methods)
(merge-into methods mcp-commands/methods session-commands/methods legacy-restore/methods)

(defn dispatch
  "Answer one request on a connection; returns the response."
  [rt conn req]
  (def m (get methods (req :method)))
  (def body
    (if m
      (try {:result (m rt conn (get req :params {}))}
        # A refusal a client acts on beyond its text ({:message :info}, the
        # replacements' errorInfo) answers both.
        ([err] (if (and (dictionary? err) (err :info))
                 {:error (err :message) :info (err :info)}
                 {:error (string err)})))
      {:error (string "unknown method " (req :method))}))
  (merge {:id (req :id)} body))

(defn make-conn
  ```A connection's state: how to send to it, its hello name, its
  subscriptions (id -> subscription), the sessions it attached to and its
  side runs.```
  [send &opt name]
  @{:send send :subs @{} :name (or name "client") :attached @{} :side-runs @{}})

(defn close-conn [rt conn]
  (wire/close rt conn)
  (interaction/close rt conn)
  (side-runs/close rt conn))

(defn serve-lines
  ```Read requests from `next-line` and answer them via `send`, each on its own
  fiber (a long call does not hold up the next). `on-request` may intercept
  one (returning a response) before dispatch. `conn` is the connection's
  state (make-conn; a new one when nil). Returns at end of input.```
  [rt next-line send &opt on-request conn]
  (def conn (or conn (make-conn send)))
  (while (def line (next-line))
    (unless (empty? (string/trim line))
      (def req (try (json/decode line) ([err] {:bad (string err)})))
      (if (req :bad)
        (send {:id nil :error (string "bad request: " (req :bad))})
        (ev/go (fn []
                 (def resp (or (and on-request (on-request conn req)) (dispatch rt conn req)))
                 # A daemon's failed command is a line of its diagnostic log
                 # (the incident timeline's, src/incident/classify.janet).
                 (when-let [note (rt :note) err (get resp :error)]
                   (note "warn" (string "Supervisor command " (req :method) " failed: Error: " err)))
                 (send resp))
               nil (ev/chan 1)))))
  (close-conn rt conn))

(defn run-stdio
  "`--mode rpc`: the wire on stdin/stdout, against an in-process runtime."
  [rt in-stream out-stream]
  (def lock (ev/lock))
  (serve-lines rt (line-reader in-stream)
               (fn [msg] (ev/with-lock lock (write-json out-stream msg)))))

# ------------------------------------------------------------------
# Agent Client Protocol (JSON-RPC 2.0 over stdio)

(defn- acp-prompt-text [prompt]
  (string/join (map |(get $ :text "") (filter |(= ($ :type) "text") prompt)) "\n"))

(defn run-acp
  ```--mode acp: initialize, session/new, session/prompt (streaming
  session/update notifications) and session/cancel. With `scratch` (a
  --no-session run's runtime over a scratch store) session/new's sessions
  live there and keep nothing, while session/load still opens a saved
  session in `rt`, as the Rust ACP mode's ephemeral create beside its
  resident load.```
  [rt in-stream out-stream &named launch-env scratch]
  (def lock (ev/lock))
  (defn send [msg] (ev/with-lock lock (write-json out-stream (merge {:jsonrpc "2.0"} msg))))
  # The runtime a session id lives in: the scratch one for a session/new's.
  (defn rt-of [sid] (if (and scratch (get-in scratch [:sessions sid])) scratch rt))
  (defn notify-updates [sid]
    (def sub (bus/subscribe ((rt-of sid) :bus) (string "agent/" sid "/stream")))
    (ev/go (fn []
             (while (def ev (ev/take (sub :chan)))
               (def d (ev :data))
               (case (d :type)
                 # The session events (engine/wire): a reply's text deltas, its
                 # calls as their blocks end, each cell's result as it settles.
                 "message_update"
                 (case (get-in d [:assistantMessageEvent :type])
                   "text_delta" (send {:method "session/update"
                                       :params {:sessionId sid
                                                :update {:sessionUpdate "agent_message_chunk"
                                                         :content {:type "text" :text (get-in d [:assistantMessageEvent :delta])}}}})
                   "toolcall_end" (when-let [call (last (filter |(= ($ :type) "toolCall") (get-in d [:message :content] [])))]
                                    (send {:method "session/update"
                                           :params {:sessionId sid
                                                    :update {:sessionUpdate "tool_call" :toolCallId (call :id)
                                                             :title "eval" :kind "execute" :status "in_progress"
                                                             :rawInput {:code (get-in call [:arguments :code])}}}}))
                   nil)
                 "tool_execution_end" (send {:method "session/update"
                                             :params {:sessionId sid
                                                      :update {:sessionUpdate "tool_call_update" :toolCallId (d :toolCallId)
                                                               :status (if (d :isError) "failed" "completed")
                                                               :content [{:type "content"
                                                                          :content {:type "text"
                                                                                    :text (get-in d [:result :content 0 :text] "")}}]}}})
                 nil)))
           nil (ev/chan 1)))
  (defn handle [req]
    (def p (get req :params {}))
    (case (req :method)
      "initialize" {:protocolVersion 1
                    :agentCapabilities {:loadSession true
                                        :promptCapabilities {:image false :audio false :embeddedContext false}}
                    :authMethods []}
      "session/new" (let [id (string "session_" (string/join (map |(string/format "%02x" $) (os/cryptorand 8))))]
                      (runtime/open-session (or scratch rt) id {:create true :cwd (need p :cwd)
                                                   :env (or launch-env {})})
                      (notify-updates id)
                      {:sessionId id})
      "session/load" (do (boot-import/await (rt :boot-import) (need p :sessionId))
                       (runtime/open-session rt (need p :sessionId) {:env (or launch-env {})})
                       (notify-updates (p :sessionId))
                       :null)
      "session/prompt" (let [srt (rt-of (need p :sessionId))
                             t (runtime/prompt srt (p :sessionId) (acp-prompt-text (need p :prompt)))
                             done (runtime/wait-task srt (t :id))]
                         {:stopReason (case (done :status) "aborted" "cancelled" "failed" "refusal" "end_turn")})
      "session/cancel" (let [srt (rt-of (need p :sessionId))] (runtime/abort srt (p :sessionId)) (runtime/resume srt (p :sessionId)) :null)
      (errorf "method not found: %s" (req :method))))
  (def next-line (line-reader in-stream))
  (while (def line (next-line))
    (unless (empty? (string/trim line))
      (def req (try (json/decode line) ([_] nil)))
      (if (nil? req)
        (send {:id :null :error {:code -32700 :message "parse error"}})
        (ev/go (fn []
                 (def r (try {:result (handle req)} ([err] {:error {:code -32603 :message (string err)}})))
                 # Notifications (no id) get no response.
                 (when (has-key? req :id) (send (merge {:id (req :id)} r))))
               nil (ev/chan 1))))))
