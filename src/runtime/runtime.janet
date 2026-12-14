# The runtime: the sessions one process holds, their lanes, and the bus.
#
# The daemon, the stdio RPC mode and the ACP mode all drive a runtime; it
# owns the agent store (one writer), runs each session's turns on its lane,
# and publishes what happens:
#   agent/<id>/stream   live: each run's session events (engine/wire: agent_start,
#                       message_start/_update/_end, tool_execution_*, turn_end,
#                       agent_end) and the session's other frames
#   agent/<id>/tasks    durable: each task status change
#   runtime/sessions    durable: session created / stopped
#   runtime/models      live: the model catalog changed (see arm-catalog)
# A client's launch environment becomes the session scope's environment; it
# is held in memory only, never stored.

(import ../locked_file :as locked-file)
(import ../log :as log)
(import ../agent_log :as agent-log)
(import ../session :as session)
(import ../catalog :as catalog)
(import ../revival :as revival)
(import ../agent :as agent)
(import ../settings :as settings)
(import ../checkpoints :as checkpoints)
(import ../autonomous :as autonomous)
(import ../telemetry :as tm)
(import ../kernel/facts :as facts)
(import ./bus :as bus)
(import ./lanes :as lanes)
(import ./interaction :as interaction)
(import ./side_runs :as side-runs)
(import ./subagents :as subagents)
(import ./entries :as entries)
(import ../kernel/worker :as worker)
(import ../ai/models :as models)
(import ../ai/live-catalog :as live-catalog)
(import ../ai/endpoint-discovery :as endpoint-discovery)
(import ../auth :as auth)
(import ../std/http :as http)
(import ../std/json :as json)
(import ../ai/prime-inference :as prime-inference)
(import ../ai/admission :as admission)
(import ../ai/responses-websocket :as responses-websocket)
(import ../engine/cache-warming :as cache-warming)
(import ../engine/wire :as wire)
(import ./session_stream :as session-stream)
(import ../mcp_client :as mcp)
(import ../mcp_catalog :as mcp-catalog)
(import ./mcp_commands :as mcp-commands)
(import ../events :as events)
(import ../engine/family :as family)
(import ../kernel/spares :as spares)
(import ../types :as types)

(import ../telemetry/session_events :as session-events)
(import ../telemetry/run_metrics :as run-metrics)
(import ../usage_report :as usage-report)

(def crash-backoff "Seconds before the first rebuild after a crash; doubled each time, at most 30." 0.25)
(def crash-give-up "Crashes in a row after which a session is closed as failed." 5)
(def stuck-cell-grace
  ```Seconds an aborted or stopping session's kernel has to take its
  interrupt before its cell is reported stuck (a launch env's
  PRIME_AGENT_STUCK_CELL_GRACE_MS overrides it).```
  20)

(var- deliver-event "A subscription's turn (set below, once prompt exists)." nil)
(var- open-passive "A passive child's open at its first use (set below, once open-session exists; runtime/entries)." nil)
(var- create-root "A kernel's `(rlm-spawn task :root true)` (set below, once prompt exists)." nil)

(defn arm-catalog
  ```The model catalog's background refresh for a session scope and its
  auth file (the startup's and the `/model` picker's): the public catalog
  and the prime-inference list, coalesced (live-catalog/arm). A cycle is
  forced when the prime-inference credential scope differs from the last
  one seen (a sign-in or out since), and one that changes the catalog
  publishes `runtime/models`. Returns at once; the credentials resolve on
  the background fiber.```
  [rt scope auth-file &named force]
  (live-catalog/arm
    (rt :catalog-gate)
    (fn [forced]
      (def [ok creds] (protect (prime-inference/credentials scope auth-file)))
      (def pi (rt :prime-inference))
      (def key (when (and ok creds) (prime-inference/scope-key (creds :api-key) (creds :team-id))))
      (when (= :unseen (rt :catalog-scope)) (put rt :catalog-scope (prime-inference/stored-scope pi)))
      (def forced (or forced (not= key (rt :catalog-scope))))
      (put rt :catalog-scope key)
      (protect (live-catalog/refresh (rt :catalog) (rt :launch-env) :force forced))
      (prime-inference/refresh pi (when ok creds) (rt :launch-env) :force forced))
    (fn [] (bus/publish (rt :bus) "runtime/models" {}))
    :force force))

(defn discovery-targets
  ```The endpoints background discovery checks (pa-core registry
  `discovery_targets`), as ai/endpoint-discovery takes them: each
  credentialed Responses model's endpoint (its websocket mode) and each
  plain built-in Chat Completions model's (its Responses route; a
  registered one keeps its declared API, so its route is never probed),
  one per provider and base URL. Loopback endpoints are never checked in
  the background: a request's own `auto` attempt learns them. Resolving a
  credential may refresh a token, so this runs on discovery's own fiber.```
  [scope auth-path]
  (def seen @{})
  (seq [m :in models/catalog
        :when (or (= (m :api) "openai-responses")
                  (and (= (m :api) "openai-completions") (nil? (m :compat)) (models/built-in? m)))
        :unless (seen [(m :provider) (m :base-url)])
        :before (put seen [(m :provider) (m :base-url)] true)
        :let [[ok t] (protect (auth/target scope auth-path (string (m :provider) "/" (m :id))))
              host (when (and ok (t :key) (t :base)) (get (http/parse-url (t :base)) :host))]
        :when (and host (not= host "localhost") (not= host "::1") (not (string/has-prefix? "127." host)))]
    {:base-url (t :base) :model-id (m :id)
     :wire (if (= (m :api) "openai-responses") :responses :chat-completions)
     :headers (merge {"Authorization" (string "Bearer " (t :key))} (get m :headers {}))}))

(def compaction-cancelled "The error an aborted compaction ends with (abort-compaction)." "Compaction cancelled")

(defn make-runtime
  ```A runtime over the agent dir `dir`. Options: :launch-env; :execution-mode
  (its telemetry's, default "daemon"); :telemetry-sinks (in place of the
  product's, see telemetry/build-client); :store-path (the store's file in
  place of <dir>/agent.wal: a run that keeps no session writes a scratch
  one); :kept-nowhere (a --no-session run's runtime: its sessions record no
  workspace checkpoints); :catalog-interval-ms (the model catalog's
  refresh period, default the hour). A launch environment with PI_OFFLINE
  set starts no catalog refresh.```
  [dir &named telemetry-sinks launch-env execution-mode store-path kept-nowhere catalog-interval-ms]
  (locked-file/make-dirs dir)
  (def store (log/open (or store-path (string dir "/agent.wal"))))
  (def env (or launch-env {}))
  # The Responses websocket probes' verdicts outlive the process.
  (responses-websocket/set-capability-path (string dir "/responses-transport.json"))
  # The live catalog loads and refreshes in the background (`catalogUrl`
  # names another catalog); nothing waits on it.
  (def catalog-stop (ev/chan 1))
  (def live (live-catalog/make dir :url (get (settings/load dir) :catalogUrl)))
  (live-catalog/start live env catalog-stop (live-catalog/package-dir env))
  # So is the MCP service catalog's remote snapshot, for a daemon (a print
  # run never lists it).
  (unless (= execution-mode "print")
    (mcp-catalog/start (mcp-catalog/make-refresher dir) env catalog-stop))
  (def rt @{:dir dir :store store :bus (bus/make-bus store) :sessions @{} :crash-backoff crash-backoff
            :launch-env env :kept-nowhere kept-nowhere :catalog-stop catalog-stop
            # The model catalog's refreshes (see arm-catalog).
            :catalog live :prime-inference (prime-inference/make dir :interval-ms catalog-interval-ms)
            :catalog-gate @{} :catalog-scope :unseen
            # The stdio MCP servers its sessions share (mcp_client's pool).
            :mcp-pool @{}
            :telemetry (tm/build-client dir env (or execution-mode "daemon") :sinks telemetry-sinks)})
  (put rt :open-passive |(open-passive rt $))
  # Event sources and subscriptions: kept timers and watches run again.
  # A print run keeps nothing, so it listens for no webhook (no :dir).
  (put rt :events (events/make-registry store (rt :bus)
                                        (fn [sid text mode trust source] (deliver-event rt sid text mode trust source))
                                        :dir (unless (= execution-mode "print") dir)))
  (events/start-all (rt :events))
  (def catalog-scope (types/make-scope :cwd (os/realpath dir) :env env))
  # A daemon checks the credentialed endpoints whose wire could change on a
  # fiber of its own (ai/endpoint-discovery).
  (unless (= execution-mode "print")
    (endpoint-discovery/discover-endpoints |(discovery-targets catalog-scope (string dir "/auth.json")) env))
  (arm-catalog rt catalog-scope (string dir "/auth.json") :force true)
  # And again each hour, as the Rust daemon's loop (pa-core
  # `spawn_hourly_refresh`), with the agent dir's credentials as they are then.
  (ev/go (fn []
           (while (not (first (protect (ev/with-deadline (/ (or catalog-interval-ms live-catalog/refresh-interval-ms) 1000)
                                         (ev/take catalog-stop)))))
             (arm-catalog rt catalog-scope (string dir "/auth.json"))))
         nil (ev/chan 1))
  rt)


(defn untrusted-prompt
  "An untrusted task's prompt as the model reads it."
  [source text]
  (string "<untrusted-event source=\"" (or source "unknown") "\">" text "</untrusted-event>"))

(defn publish-stream
  "Publish `data` on a session's live stream (runtime/session_stream)."
  [rt id data]
  (session-stream/publish rt id data))

(defn- note
  ```A line in the daemon's diagnostic log (src/agent_log.janet), when the
  runtime is a daemon's (it sets :note).```
  [rt level msg]
  (when-let [f (rt :note)] (f level msg)))

(defn- record-crash [rt id err &opt kind]
  (def rec {:session id :at (os/time) :error (string err) :kind (or kind "kernel")})
  (note rt "error" (string "Session " id " crashed: " (first (string/split "\n" (string err)))))
  (log/append (rt :store) "crashes" rec)
  (bus/publish (rt :bus) (string "agent/" id "/crashed") rec :durable true)
  (publish-stream rt id
                  {:type "session_crashed" :kind (rec :kind) :message (string err) :error (string err)}))

(defn- abandoned-stuck?
  ```Wait the stuck-cell grace for session `id`'s kernel `k` to take the
  interrupt it was sent (`taken`, worker/kernel-interrupt's channel). A
  thread that did not holds a cell no cancellation reaches: the kernel is
  abandoned and the crash recorded as `stuck`. Returns whether it was.```
  [rt id k taken]
  (def grace (if-let [ms (get (rt :launch-env) "PRIME_AGENT_STUCK_CELL_GRACE_MS")]
               (/ (scan-number ms) 1000)
               stuck-cell-grace))
  (unless (try (ev/with-deadline grace (ev/take taken)) ([_] nil))
    # Abandoned once: an abort's wait and a stop's can overlap.
    (when (k :open)
      (def why (string/format "a kernel cell did not stop within %d ms of its interrupt: a host call is not observing the cell's cancellation"
                              (math/round (* 1000 grace))))
      (worker/kernel-abandon k why)
      (record-crash rt id why "stuck")
      true)))

(defn- concurrently
  ```Run `(f x)` for every `x` of `xs` at once and wait for all of them; the
  first failure is raised once every one ended. A stop's sessions each wait
  their own stuck-cell grace, so they wait it together, never one after
  another.```
  [f xs]
  (def done (ev/chan (length xs)))
  (each x xs (ev/go (fn [] (ev/give done (try [true (f x)] ([err fib] [false err fib])))) nil (ev/chan 1)))
  (def failed (find |(not (first $)) (seq [_ :in xs] (ev/take done))))
  (when failed (propagate (failed 1) (failed 2))))

(defn stop-session
  "Close a session: abort its turn, end its kernel, release its lease."
  [rt id]
  # Its passive children (and it, passive) are let go unopened.
  (put-in rt [:passive id] nil)
  (each cid (seq [[cid parent] :pairs (get rt :passive {}) :when (= parent id)] cid) (put-in rt [:passive cid] nil))
  (when-let [e (get-in rt [:sessions id])]
    (put e :stopping true)
    # A session's sub-agents end with it.
    (concurrently |(stop-session rt $) (seq [[cid ce] :pairs (rt :sessions) :when (= id (ce :parent))] cid))
    # The user's running `!` command is killed first (runtime/user_bash).
    (when-let [b (e :user-bash)] ((b :abort)))
    (side-runs/stop-session rt id)
    (interaction/cancel rt id)
    (lanes/stop (e :lane))
    # A cell still on the engine after the grace is reported, and its
    # kernel let go: the close below never waits on a blocked thread.
    (def k (get-in e [:session :kernel]))
    (when (and (not (e :failed)) (get k :open))
      (abandoned-stuck? rt id k (worker/kernel-interrupt k "session stopped")))
    # The session's end: its capability events around `agent session ended`.
    (def sid (session-events/session-uuid id))
    (def ended (facts/capability-events (e :capability-counts) sid))
    (each [name props] (ended :before) (tm/track (rt :telemetry) name props))
    (tm/track (rt :telemetry) "agent session ended"
              (merge (e :run-totals)
                     # How its credentials resolved since it opened (counts only).
                     (auth/auth-strategy-properties (e :auth-baseline))
                     {:session_id sid :duration_ms (math/round (* 1000 (- (os/clock :monotonic) (e :opened-at))))
                      :terminal_outcome (if (e :failed) "error" "success")}))
    (each [name props] (ended :after) (tm/track (rt :telemetry) name props))
    # Provider admission's counts since the last session's end, when any
    # request waited or a provider pushed back (counts only).
    (def admitted (admission/take-stats))
    (unless (all zero? (values admitted))
      (tm/track (rt :telemetry) "agent provider admission"
                {:session_id sid :admission_waited_count (admitted :waited-count)
                 :admission_wait_ms (admitted :wait-ms) :provider_throttled_count (admitted :throttled-count)
                 :admission_decrease_count (admitted :decrease-count)
                 :provider_slot_queued_count (admitted :slot-queued-count)
                 :provider_key_cooldown_wait_count (admitted :cooldown-wait-count)
                 :provider_key_rotation_count (admitted :key-rotation-count)
                 :provider_bad_key_count (admitted :bad-key-count)}))
    # What endpoint discovery did since the last session's end, when it
    # probed or moved an endpoint (counts only, never a host).
    (def discovered (endpoint-discovery/take-counts))
    (unless (all zero? (values discovered))
      (tm/track (rt :telemetry) "agent endpoint discovery"
                {:session_id sid :endpoint_probe_count (discovered :probes)
                 :endpoint_found_responses_count (discovered :found-responses)
                 :endpoint_found_websocket_count (discovered :found-websocket)
                 :endpoint_upgrade_count (discovered :upgrades)
                 :endpoint_demotion_count (discovered :demotions)}))
    # Its requests' Responses transport choices, when any request made one
    # (counts only; pa-core telemetry `agent responses transport`).
    (def transport (responses-websocket/take-counts id))
    (unless (empty? transport)
      (tm/track (rt :telemetry) "agent responses transport"
                (table/to-struct
                  (merge {:session_id sid}
                       (tabseq [[k name] :in [[:websocket-requests "responses_websocket_request_count"]
                                              [:delta-requests "responses_delta_request_count"]
                                              [:full-context-requests "responses_full_context_request_count"]
                                              [:sse-fallbacks "responses_sse_fallback_count"]
                                              [:stale-continuation-retries "responses_stale_continuation_retry_count"]
                                              [:auto-websocket "responses_auto_websocket_count"]
                                              [:auto-sse-one-shot "responses_auto_sse_one_shot_count"]
                                              [:auto-sse-no-websocket-wire "responses_auto_sse_no_websocket_wire_count"]
                                              [:auto-sse-unsupported "responses_auto_sse_unsupported_count"]
                                              [:auto-sse-demoted "responses_auto_sse_demoted_count"]
                                              [:probes "responses_probe_count"]
                                              [:probe-failures "responses_probe_failed_count"]
                                              [:websocket-without-wire "responses_websocket_without_wire_count"]]]
                         name (get transport k 0))))))
    # A given-up session was closed when it was given up on.
    (unless (e :failed) (session/close (e :session)))
    # Its fold is kept for the next process (the catalog's info sidecar).
    (catalog/persist (rt :store) id)
    (put (rt :sessions) id nil)
    (unless (e :parent) (subagents/session-changed rt id))
    (bus/publish (rt :bus) "runtime/sessions" {:event "stopped" :id id} :durable true))
  true)

(defn- rebuild
  ```A crashed session's self-heal: close what is left of it and open it again
  from its transcript with a fresh kernel, waiting longer after each crash in
  a row; past the give-up count the session is closed as failed. Its
  running sub-agents' sessions are stopped first.```
  [rt entry]
  (def id (entry :id))
  (def n ((update entry :crashes inc) :crashes))
  # Its running sub-agents end with the lifetime that crashed (their ledger
  # edges stay): the rebuilt session lists them again as settled children,
  # their cut-off runs failed (parent_death.rs).
  (def fam (get-in entry [:session :family]))
  (concurrently |(stop-session rt $)
                (seq [c :in (values (get fam :children {})) :when (and (= (c :status) :running) (get-in rt [:sessions (c :id)]))]
                  (c :id)))
  (try (session/close (entry :session)) ([_] nil))
  (if (> n crash-give-up)
    (do (put entry :failed true)
      (note rt "error" (string "Session " id " failed after " n " crashes in a row"))
      (bus/publish (rt :bus) (string "agent/" id "/failed") {:crashes n} :durable true)
      (publish-stream rt id {:type "session_failed" :failures n}))
    (do
      (ev/sleep (min 30 (* (rt :crash-backoff) (math/pow 2 (dec n)))))
      (put entry :session (session/open (rt :store) id (entry :opts)))
      (each cid (subagents/reopen-children rt id)
        (unless (get-in rt [:sessions cid]) (put-in rt [:passive cid] id)))
      (note rt "info" (string "Recovered session " id))
      (bus/publish (rt :bus) (string "agent/" id "/recovered") {:crashes n} :durable true)
      (publish-stream rt id {:type "session_recovered" :failures n}))))

(defn open-session
  ```Open (or create) session `id` in the runtime. Options: :cwd :model
  :env (the client's launch environment) :script (faux turns) :create.```
  [rt id opts]
  # A session given up on after repeated crashes is closed (its lease went
  # with it); an open ends what is left of it through the stop path (its
  # side runs, its question, its telemetry) and makes it a session of its
  # own again.
  (when-let [e (get-in rt [:sessions id])]
    (unless (e :failed) (break e))
    (stop-session rt id))
  # Opens of one session overlap (a client's, a revival's, a scheduled job's
  # wake): a later one waits for the open under way, then answers what it
  # opened (or tries again after its failure), so the lease is taken once.
  (when-let [waiters (get-in rt [:opening id])]
    (def ch (ev/chan 1))
    (array/push waiters ch)
    (ev/take ch)
    (break (open-session rt id opts)))
  # A sub-agent's session opened on its own (its heartbeat's fire, a
  # client) opens under its parent's family, as its spawn opened it.
  (def known (session/record (rt :store) id))
  (def parent (or (opts :subagent-of) (get known :subagentOf)))
  (def opts (if (or (nil? parent) (opts :child-host))
              opts
              (let [pe (open-session rt parent {})
                    child (get-in known [:launch :child] {})
                    pol (get child :policy {})]
                (when-let [e (get-in rt [:sessions id])] (break e))
                (merge opts {:depth (child :depth) :max-depth (child :max-depth) :role :child :max-steps (child :max-steps)
                             :tool-modules (child :tool-modules) :kept-nowhere true
                             # Its transcript is kept, so it has a harness store of its own.
                             :own-harness (not (rt :kept-nowhere))
                             :policy (merge pol {:reach (keyword (get pol :reach "full")) :trust (keyword (get pol :trust "owner"))})
                             :parent-meter (get-in pe [:session :meter])
                             :child-host (fn [call payload] (family/child-calls (get-in rt [:sessions parent :session :family]) id call payload))}))))
  (put-in rt [:passive id] nil)
  (def waiters @[])
  (put-in rt [:opening id] waiters)
  (defer (do (put-in rt [:opening id] nil) (each ch waiters (ev/give ch true)))
    (def store (rt :store))
    (def revived (not (nil? (session/record store id))))
    (def stream-seq (bus/stream-counter (rt :bus) id))
    (def counts @{})
    # The session's faux script (a test seam): one queue per session,
    # faux/<id>, given at create or open and kept in the store as it is
    # read, so a rebuild, a revival or a fork answers from where it was.
    (def script (or (opts :script) (get-in rt [:faux id])
                    (when-let [kept (log/get-key store (string "faux/" id))] (array ;kept))))
    (when script
      (put-in rt [:faux id] script)
      (log/put-key store (string "faux/" id) script))
    # The session's sub-agents are runtime sessions of their own (Rust's
    # family.rs): each opened as a session with its own lane, transcript
    # (under session-artifacts/<parent>/<child>/) and kernel, recorded in the
    # spawn ledger, its turn a task in its lane; it stays open, settled,
    # once its run ends (a heartbeat of its own prompts it there) and ends
    # with its parent. A cancel aborts its turn; a delete stops it.
    # The session's wire payloads (engine/wire): a run's frames between its
    # begin and finish, over the session's conversation as it is then (a
    # rebuild's included).
    (def wire-builder (wire/make-builder |(get-in rt [:sessions id :session :messages])
                                         |(when-let [mid (get-in rt [:sessions id :session :model-id])]
                                            (try (models/find-model mid) ([_] nil)))))
    (def family-ops
      {:open (fn [copts]
               (def scope (copts :scope))
               (def cid (scope :session-id))
               (def child {:depth (copts :depth) :max-depth (copts :max-depth) :policy (copts :policy) :max-steps (copts :max-steps)
                           :tool-modules (copts :tool-modules)})
               ((open-session rt cid (merge child
                                            {:create true :cwd (scope :cwd) :model (copts :model) :env (scope :env)
                                             :subagent-of id :script (copts :script) :role :child :kept-nowhere true
                                             :own-harness (not (rt :kept-nowhere))
                                             :parent-meter (copts :parent-meter)
                                             :launch {:session-dir (string (rt :dir) "/session-artifacts/" id "/" cid)
                                                      :child child}
                                             :child-host (fn [call payload]
                                                           (family/child-calls (get-in rt [:sessions id :session :family]) cid call payload))}))
                :session))
       :run (fn [s text]
              (def cid ((s :scope) :session-id))
              (def lane (get-in rt [:sessions cid :lane]))
              # A stopped lane leaves its running task as it was, for a
              # revival: the child's own stop ends the wait.
              (def r (or (lanes/await-task lane ((lanes/submit lane "prompt" text :source "rlm-spawn") :id))
                         (error "the child's session stopped")))
              (if (= (r :status) "done") (r :result) (error (or (r :error) (string "the child's turn was " (r :status))))))
       :close (fn [s] nil)
       :cancel (fn [c]
                 (when-let [ce (get-in rt [:sessions (c :id)])]
                   (lanes/abort (ce :lane))
                   (when (get-in ce [:session :kernel :open]) (worker/kernel-interrupt (get-in ce [:session :kernel]) "cancelled"))
                   (lanes/resume (ce :lane))))
       :delete (fn [c] (stop-session rt (c :id)))})
    (def sopts (merge opts {:dir (rt :dir) :script script :on-family (subagents/on-family rt id) :family-ops family-ops
                            # Its kernel is a spare built ahead of time when the daemon keeps them.
                            :spares (rt :spares)
                            :kept-nowhere (or (opts :kept-nowhere) (rt :kept-nowhere))
                            # A daemon launched with PRIME_AGENT_TEST_SEAMS gives its kernels
                            # the fault-injection seams (worker's `test-crash`), in a test
                            # build only (worker/test-build).
                            :kernel-extra (if (get (rt :launch-env) "PRIME_AGENT_TEST_SEAMS")
                                            (merge (get opts :kernel-extra {}) {:test-seams true})
                                            (opts :kernel-extra))
                            :mcp-login-ui (mcp-commands/login-ui rt id)
                            :mcp-pool (rt :mcp-pool)
                            # A daemon's session logs its warnings and errors to the
                            # daemon's diagnostic log (src/agent_log.janet).
                            :log (when (rt :note)
                                   (fn [level msg data]
                                     (unless (= level :debug)
                                       (agent-log/append (rt :dir) (string level) (get data :component "coding-agent.session") msg
                                                         (merge {:sessionId id} (struct ;(kvs data)))))))
                            # costLimits.perDay reads the agent dir's day from the spend history.
                            :day-ledger (usage-report/day-ledger store)
                            :on-fact |(facts/note counts $0 $1)
                            # The runtime's host calls: the user's questions, the daemon's scheduled jobs, then events.
                            :runtime-host-call (fn [call payload]
                                                 (def child-r (if-let [f (opts :child-host)] (f call payload) :unhandled))
                                                 (def r (cond
                                                          (not= child-r :unhandled) child-r
                                                          (= call "user.ask") (interaction/ask rt id payload)
                                                          (= call "session.create-root") (create-root rt id payload)
                                                          # The kernel's usage reads (session-info "usage").
                                                          (= call "usage.session") (usage-report/session-spend store id)
                                                          # The quotas of the sign-ins the calling session sees (its scope's environment).
                                                          (= call "usage.quotas")
                                                          (usage-report/quota-report (rt :dir) (get-in rt [:sessions id :session :scope])
                                                                                     (math/floor (* 1000 (os/clock :realtime)))
                                                                                     :refresh (payload :refresh))
                                                          (rt :host-calls) ((rt :host-calls) id call payload)
                                                          :unhandled))
                                                 (if (= r :unhandled)
                                                   (events/handle (rt :events) id (get-in rt [:sessions id :session :scope]) call payload)
                                                   r))
                            :on-event (fn [e]
                                          # The running task's metrics (telemetry/run_metrics).
                                          (when-let [m (get-in rt [:sessions id :run-meter])]
                                            (run-metrics/note m e (os/clock :monotonic)))
                                          # The cache seam's counters, beside the runs (a warmer refreshes between them).
                                          (when-let [t (get-in rt [:sessions id :run-totals])]
                                            (cache-warming/fold t e))
                                          # A scripted reply was read: what is left is kept.
                                          (when (and script (= (e :type) :model-request))
                                            (log/put-key store (string "faux/" id) script))
                                          (each w ((wire-builder :event) e) (publish-stream rt id w)))
                            # A failed acceptance-check round steers onto the session.
                            :on-checks-failed |(lanes/submit (get-in rt [:sessions id :lane]) "steer" $)}))
    (def s (session/open store id sopts))
    (def entry @{:id id :session s :crashes 0 :stream-seq stream-seq :capability-counts counts :opened-at (os/clock :monotonic)
                 :auth-baseline (auth/auth-metrics)
                 # Its streamed text, paced and merged (engine/wire).
                 :coalescer (session-stream/coalescer rt id)
                 :parent parent
                 :run-totals (run-metrics/totals)
                 # The cache-read baseline its runs' metrics share (telemetry/run_metrics).
                 :cache-baseline @{}
                 # The --models scope the session's launch resolved (session.cycle_model's list).
                 :scoped-models (get-in (session/record store id) [:launch :scoped-models] [])
                 # A rebuild reopens the saved session, never creates it.
                 :opts (put (merge sopts) :create nil)})
    (def runner
      (fn [task]
        (when (entry :failed) (errorf "session %s failed after repeated crashes" id))
        (def s (entry :session))
        # A compaction the client asked for runs in the lane, between turns.
        (when (= (task :kind) "compact")
          (def [ok r] (protect (agent/compact s :instructions (task :text))))
          (unless ok
            # An aborted compaction is recorded as cancelled, never as failed.
            (when (= r compaction-cancelled) ((s :on-event) {:type :compaction :phase :end :aborted true}))
            (error r))
          (session/save-new-messages store s)
          (break (if r {:replaced (r :replaced) :kept (r :kept)} {:replaced 0})))
        (def untrusted (= (keyword (task :trust)) :untrusted))
        (each w ((wire-builder :begin)) (publish-stream rt id w))
        (put s :take-steers |(lanes/take-steers (entry :lane)))
        # A user's turn waiting in the lane (the owner's prompt, follow-up
        # or steer) cancels a goal continuation's backoff window.
        (put s :user-input-waiting
             (fn [] (truthy? (find |(and (= (keyword ($ :trust)) :owner) (not ($ :continuation))
                                         (index-of ($ :kind) ["prompt" "follow-up" "steer"]))
                                   (get-in entry [:lane :queue])))))
        (def started (os/clock :monotonic))
        (put entry :run-meter (run-metrics/start started (entry :cache-baseline)))
        # A continuation's notice is the daemon's own text, never wrapped as untrusted.
        (def texts (map |(if (and untrusted (not (task :continuation))) (untrusted-prompt (task :source) $) $) (get task :texts [(task :text)])))
        # Follow-ups batched into this turn (follow-up mode "all"): each is
        # its own user row, the newest the turn's prompt.
        (each text (slice texts 0 -2) (array/push (s :messages) {:role :user :text text}))
        (def [ok r] (protect (session/turn store s (last texts) :trust (when untrusted :untrusted) :images (task :images))))
        (when script (log/put-key store (string "faux/" id) script))
        # A sub-agent's spend since its last turn lands in its parent's transcript.
        (when parent (subagents/attribute-child-usage rt id (if (= (task :source) "rlm-spawn") "spawn_task" "direct_user")))
        (defn run-completed [outcome &opt result]
          (def metrics (run-metrics/finish (entry :run-meter) :outcome outcome :stop (get result :stop)
                                           :final-text (get result :text) :error (unless ok r)
                                           :run-index (inc ((entry :run-totals) :run_count))))
          (put entry :run-meter nil)
          (run-metrics/add-run (entry :run-totals) (if (= (task :kind) "prompt") "prompt" "continuation") outcome metrics)
          (tm/track (rt :telemetry) "agent run completed"
                    (session-events/run-completed id :outcome outcome :kind (task :kind)
                                                  :duration-ms (* 1000 (- (os/clock :monotonic) started))
                                                  :model (s :model-id) :provider (get (try (models/find-model (s :model-id)) ([_] nil)) :provider)
                                                  :steps (get result :steps) :stop (get result :stop) :metrics metrics)))
        (unless ok
          (run-completed (if (= r lanes/abort-reason) "aborted" "error"))
          # A dead kernel is a crash: the turn fails with the reason and is not
          # run again; the session is rebuilt for the next one.
          (when (get-in s [:kernel :crashed])
            (record-crash rt id r)
            (ev/go (fn [] (rebuild rt entry)) nil (ev/chan 1)))
          # The stream's clients see the run end (aborted, or failed with its
          # reason), never a turn left running (a provider refusing the first
          # request leaves no other event).
          (each w ((wire-builder :finish) (if (= r lanes/abort-reason)
                                            {:stop "aborted"}
                                            {:stop "error" :error (string r)}))
            (publish-stream rt id w))
          (error r))
        (put entry :crashes 0)
        (run-completed "success" r)
        (each w ((wire-builder :finish) {:stop (string (r :stop))}) (publish-stream rt id w))
        {:text (r :text) :stop (string (r :stop)) :steps (r :steps)}))
    (def lane (lanes/make-lane store id runner
                               |(bus/publish (rt :bus) (string "agent/" id "/tasks") $ :durable true)
                               |(publish-stream rt id {:type "queue_update" :queue $})))
    (def conf (settings/load (rt :dir) ((s :scope) :cwd)))
    # `providerLimits` caps each provider's requests in flight across the
    # process; every session's start applies the settings as they read now.
    (admission/set-provider-limits (tabseq [[provider limits] :pairs (get conf :providerLimits {})
                                            :when (limits :maxConcurrent)]
                                     provider (limits :maxConcurrent)))
    (put lane :steering-mode (get conf :steeringMode "all"))
    (put lane :follow-up-mode (get conf :followUpMode "one-at-a-time"))
    (lanes/start lane)
    (put entry :lane lane)
    (put (rt :sessions) id entry)
    # The live children its ledger records come back with it as settled
    # children, passive (family.rs `reopen_children`, `open_passive`): each
    # session is opened, on its own transcript under the family, at its
    # first use (a task, a client's command, a due job), never up front.
    (each cid (subagents/reopen-children rt id)
      (unless (get-in rt [:sessions cid]) (put-in rt [:passive cid] id)))
    # A sub-agent's roster row is its ledger row's (subagents/on-family).
    (unless parent (subagents/session-changed rt id))
    (unless (or revived parent) (tm/track (rt :telemetry) "agent started" {:session_id (session-events/session-uuid id)}))
    (bus/publish (rt :bus) "runtime/sessions" {:event "opened" :id id} :durable true)
    entry))

(set open-passive (fn [rt id] (open-session rt id {})))

(defn- entry-of
  "Open session `id`'s entry; a passive child (reopen-children) is opened for it."
  [rt id]
  (or (entries/live rt id) (errorf "no open session %s" id)))

(defn prompt
  ```Queue a prompt (kind "prompt", "follow-up" or "steer"); returns the
  task. Options: :trust (:untrusted runs its turn behind the trust gate,
  its text wrapped as an <untrusted-event>), :source, :images (the
  prompt's attachments, {:data :mime}) and :agent-message (lanes/submit).```
  [rt id text &opt kind &named trust source images agent-message]
  (lanes/submit ((entry-of rt id) :lane) (or kind "prompt") text :trust trust :source source :images images
                :agent-message agent-message))

(defn submit-input
  ```An input on agent/<id>/input: stored as a durable event, then queued as a
  task in the session. Returns {:seq :task :admission}.```
  [rt id text &named kind source trust]
  (def e (entry-of rt id))
  (def ev (bus/publish (rt :bus) (string "agent/" id "/input") {:text text :kind (or kind "prompt")}
                       :durable true :trust (or trust :owner) :source source))
  (def t (lanes/submit (e :lane) (or kind "prompt") text :trust (or trust :owner) :source source))
  {:seq (ev :seq) :task (t :id) :admission (lanes/admission (e :lane) t)})

(defn abort
  ```Abort the running turn (its cells too) and park the session's lane. A
  kernel that has not taken the interrupt within the stuck-cell grace holds
  a cell no cancellation reaches: it is abandoned, the crash reported as
  `stuck`, and the session rebuilt from its transcript (unless it is
  stopping).```
  [rt id]
  (def e (entry-of rt id))
  (def t (lanes/abort (e :lane)))
  (interaction/cancel rt id)
  (agent/abort-retry (e :session))
  (def k (get-in e [:session :kernel]))
  (when (get k :open)
    (def taken (worker/kernel-interrupt k "aborted"))
    (ev/go (fn [] (when (and (abandoned-stuck? rt id k taken) (not (e :stopping))) (rebuild rt e)))
           nil (ev/chan 1)))
  t)

(set deliver-event
     (fn [rt id text mode &opt trust source]
       (if (or (get-in rt [:sessions id]) (session/record (rt :store) id))
         (do
           # A saved session that is not open is woken for its event.
           (open-session rt id {})
           (prompt rt id text (if (= mode "steer") "steer" "follow-up") :trust trust :source source))
         :gone)))

(set create-root
     (fn [rt creator p]
       # A session of its own beside `creator` (root_sessions.rs): in its
       # directory and environment, its header naming the creator's
       # transcript, named, running the task as its first prompt; a faux
       # creator's answers from its children's script.
       (def scope (get-in rt [:sessions creator :session :scope]))
       (def id (string "session_" (string/join (map |(string/format "%02x" $) (os/cryptorand 8)))))
       (open-session rt id {:create true :cwd (scope :cwd) :model (p :model) :env (scope :env)
                            :parent-session ((session/record (rt :store) creator) :locator)
                            :script (when (= (p :model) "faux")
                                      (when-let [s (types/scope-getenv scope "PRIME_AGENT_FAUX_CHILD_SCRIPT")]
                                        (array ;(json/decode s))))})
       (when-let [name (p :name)] (session/rename (rt :store) id name (get-in rt [:sessions id :session])))
       (prompt rt id (p :task))
       {:session_id id :active_session_id id :name (p :name)
        :session_file ((session/record (rt :store) id) :locator) :model (p :model)}))

(defn resume "Unpark a session's lane." [rt id] (lanes/resume ((entry-of rt id) :lane)) true)

(defn abort-and-send-queued
  ```Abort the running turn and keep the queue going: the steers it had not
  read run next, together.```
  [rt id]
  (abort rt id)
  (resume rt id)
  {:parked false})

(defn withdraw
  ```Take a session's queued client input out, oldest first: {:withdrawn
  [{:id :kind :text}]}. Agent messages stay: they are the inbox's, which a
  queue clear empties (src/runtime/agent_controls.janet).```
  [rt id]
  {:withdrawn (map |{:id ($ :id) :kind ($ :kind) :text ($ :text)}
                   (lanes/withdraw-all ((entry-of rt id) :lane) |(nil? ($ :agent-message))))})

(defn restore-input
  ```Put withdrawn `texts` back as steers (a running turn reads them at its
  next step, together): {:tasks [{:task :admission}]}.```
  [rt id texts]
  {:tasks (map |(let [r (submit-input rt id $ :kind "steer")] {:task (r :task) :admission (r :admission)}) texts)})

(defn queue-view "A session's queue view (lanes/view)." [rt id] (lanes/view ((entry-of rt id) :lane)))

(defn edit-queued
  ```Edit row `index` of `list` in a session's queue view, when it shows
  `expected` (lanes/edit): "applied" or "rejected".```
  [rt id list index expected change]
  (lanes/edit ((entry-of rt id) :lane) list index expected change))

(defn messages
  "A session's conversation as wire data."
  [rt id]
  (map |(merge $ {:role (string ($ :role))}) (get-in (entry-of rt id) [:session :messages])))

(defn task "A task's stored record." [rt task-id] (log/get-key (rt :store) (string "task/" task-id)))

(defn wait-task
  "Wait (polling the store) until a task settles or `timeout` seconds pass."
  [rt task-id &opt timeout]
  (def deadline (+ (os/clock :monotonic) (or timeout 600)))
  (var t (task rt task-id))
  (while (and t (index-of (t :status) ["queued" "running"]) (< (os/clock :monotonic) deadline))
    (ev/sleep 0.02)
    (set t (task rt task-id)))
  t)

(defn list-sessions
  "Saved sessions, with whether this runtime holds each open."
  [rt]
  (map |(merge $ {:open (truthy? (get-in rt [:sessions ($ :id)]))}) (session/list-sessions (rt :store))))


(defn revive
  ```Reopen every session with work a previous process left unfinished and
  queue that work again (as the same tasks). A task the dead daemon was
  running is judged by its transcript (src/revival.janet): one whose answer
  was saved is settled as done, one whose prompt was saved continues behind
  the interrupted-turn notice (its calls left without a result answered
  first), one with nothing saved runs again, and one a daemon died under
  before is settled as failed; the death is recorded in the crash log.
  `only` (ids) limits it to those sessions and to the tasks the import
  brought in (:source "rust-daemon"): the ones a Rust daemon's unfinished
  tasks were imported for after the boot (src/agent_state.janet), while
  this daemon already serves, so a task of its own is never judged dead.
  Returns the revived ids.```
  [rt &opt opts only]
  (def ids @[])
  (def store (rt :store))
  (def wanted? (if only |(index-of ($ :id) only) (fn [_] true)))
  (def pending (if only
                 |(filter |(= ($ :source) "rust-daemon") (lanes/pending store $))
                 |(lanes/pending store $)))
  # A sub-agent's unfinished turn is not run again: its parent lists it as
  # failed (subagents/reopen-children).
  (each rec (filter |(and ($ :subagentOf) (wanted? $)) (session/list-sessions store :subagents true))
    (each t (pending (rec :id))
      (log/put-key store (string "task/" (t :id))
                   (merge t {:status "failed" :error "interrupted: the daemon restarted while it ran"}))))
  (each rec (filter wanted? (session/list-sessions store))
    (def id (rec :id))
    (def work @[])
    (var end nil)
    (var settled false)
    (each t (pending id)
      # A Rust notice turn (an empty prompt, src/agent_state.janet) starts
      # with the inbox row it delivered, not a user message.
      (def notice (empty? (get t :text "")))
      # A compaction cut off by the death just runs again.
      (if (and (= (t :status) "running") (not= (t :kind) "compact"))
        (let [evidence (if (t :pickedUpMs)
                         (revival/transcript-evidence (session/transcript-rows store id) (t :pickedUpMs)
                                                      (when notice revival/rust-notice-type))
                         :unstarted)
              [message action] (revival/host-death evidence (dec (get t :attempts 1)))]
          (log/append store "crashes" {:session id :at (os/time) :kind "daemon_restart" :error message})
          (set end :daemon-restart)
          (cond
            (= evidence :answered) (log/put-key store (string "task/" (t :id)) (merge t {:status "done" :result {:revived "answered"}}))
            # A second death in a row under the same turn: it is not run again.
            (= action :settle) (do (log/put-key store (string "task/" (t :id)) (merge t {:status "failed" :error message}))
                                   (set settled true))
            # An interrupted turn: the notice replaces its batched texts too (the cut-off turn's rows hold them).
            (= evidence :interrupted)
            (array/push work (put (merge t {:text revival/turn-interrupted-notice :continuation true}) :texts nil))
            # A notice turn none of whose rows were saved read inbox rows
            # only the dead Rust daemon held: nothing is left to run.
            notice (log/put-key store (string "task/" (t :id))
                                (merge t {:status "failed" :error "a Rust notice turn whose inbox rows were not saved: nothing to run"}))
            (array/push work t)))
        (array/push work t)))
    # A session whose turn was settled is rebuilt all the same, so the
    # calls that turn left without a result are answered. Programs a Rust
    # daemon's commands left running in it, stopped by the import, are
    # counted with its own (revival/rust-reaped-key).
    # The count is taken here whether or not a notice names it, so a later
    # death's notice never counts it again.
    (def reaped-key (revival/rust-reaped-key id))
    (def reaped-extra (get (log/get-key store reaped-key) :count 0))
    (when (log/get-key store reaped-key) (log/delete-key store reaped-key))
    (when (or settled (not (empty? work)))
      (def e (open-session rt id (merge (or opts {}) (if end {:interrupted-end end :reaped-extra reaped-extra} {}))))
      (each t work
        (lanes/submit (e :lane) (t :kind) (t :text) :id (t :id) :attempts (t :attempts)
                      :trust (keyword (get t :trust "owner")) :source (t :source) :continuation (t :continuation)))
      (array/push ids id)))
  ids)

(defn- session-of [rt id] ((entry-of rt id) :session))

(defn set-model
  "Switch a session's model (within the settings' allowedModels); later turns use it."
  [rt id model-id]
  (def s (session-of rt id))
  (settings/assert-model-allowed (settings/load (rt :dir) ((s :scope) :cwd)) model-id)
  (put s :model-id model-id)
  (log/put-key (rt :store) (string "session/" id) (merge (session/record (rt :store) id) {:model model-id}))
  # The next session starts on it, and it heads the recent models
  # (pa-runtime handlers/model.rs); an id outside the catalog (a custom
  # model) has no provider to record.
  (when-let [model (try (models/find-model model-id) ([_] nil))]
    (settings/set-default-model-and-provider (settings/open (rt :dir) :cwd ((s :scope) :cwd))
                                             (string (model :provider)) (model :id)))
  model-id)

(defn set-mcp-servers
  ```Replace the MCP servers client `owner` supplies session `id`, fenced by
  its owner id (mcp_client's set-client-servers); a non-empty list is
  refused while a turn runs. The session's rebuilds keep them, in memory
  only. Returns {:changed :servers}.```
  [rt id owner servers]
  (def entry (entry-of rt id))
  (when (and (not (empty? servers)) (get-in entry [:lane :running]))
    (error "MCP servers cannot change while a turn runs"))
  (def r (mcp/set-client-servers ((entry :session) :mcp) owner servers))
  (when (r :changed)
    (put (entry :opts) :client-mcp (unless (empty? servers) {:owner owner :servers servers}))
    (session/refresh-mcp-prompt (entry :session)))
  r)

(defn fork
  ```A new session holding a copy of `id`'s conversation (with :entry-id, up
  to that entry by the fork rules of session/fork-transcript); returns
  {:id :selected-text}.```
  [rt id &opt new-id &named entry-id position]
  (def new-id (or new-id (string "session_" (string/join (map |(string/format "%02x" $) (os/cryptorand 8))))))
  (when-let [e (get-in rt [:sessions id])] (session/save-new-messages (rt :store) (e :session)))
  # The fork answers from what is left of its source's faux script.
  (when-let [left (or (get-in rt [:faux id]) (log/get-key (rt :store) (string "faux/" id)))]
    (log/put-key (rt :store) (string "faux/" new-id) left))
  (session/fork-transcript (rt :store) id new-id :entry-id entry-id :position position))

(defn children
  "The roster of a session's sub-agents."
  [rt id]
  (map |{:id ($ :id) :name ($ :name) :status (string ($ :status)) :worktree ($ :worktree)}
       (values (get-in (session-of rt id) [:family :children] {}))))

(defn usage
  "A session's token use and its cost on its model."
  [rt id]
  (def s (session-of rt id))
  (def u (table/to-struct (s :usage)))
  (table/to-struct (merge u {:model (s :model-id) :cost (models/cost (models/find-model (s :model-id)) u)})))

(defn abort-compaction
  ```Abort the compaction session `id`'s lane is running (a client's
  `session.compact`): its summary request ends, nothing is cut, the
  compaction ends with compaction-cancelled and is recorded as cancelled
  (its `compaction` end event says :aborted), and the lane goes on.
  Returns whether one was running.```
  [rt id]
  (def [task f] (or (get-in (entry-of rt id) [:lane :running]) []))
  (when (= "compact" (get task :kind))
    (ev/cancel f compaction-cancelled)
    true))

(defn compact
  ```Compact a session's conversation (see agent/compact) as a task in its
  lane, after the running turn: {:replaced :kept}, {:replaced 0} when there
  was nothing to cut. A parked lane is refused: it would hold the
  compaction until a resume.```
  [rt id &opt focus]
  (def lane ((entry-of rt id) :lane))
  (when (lane :parked) (errorf "session %s's queue is parked: resume it before compacting" id))
  (def t (wait-task rt ((lanes/submit lane "compact" focus) :id)))
  (cond
    (= (t :status) "done") (t :result)
    (= (t :error) compaction-cancelled) (error compaction-cancelled)
    (errorf "compaction %s: %s" (t :status) (get t :error ""))))

(defn autonomous-command
  ```Apply `/autonomous <args>` (on with its budget flags, off, or status) to
  session `id`'s autonomous run and keep its `autonomous_status` row in the
  transcript, shown to the user; returns the row {:custom :text :details}.```
  [rt id args]
  (def s (session-of rt id))
  (def row (autonomous/command (s :autonomous) (or args "")))
  (array/push (s :messages) {:role :user :custom (row :custom) :text (row :text) :details (row :details) :display true})
  (session/save-new-messages (rt :store) s)
  row)

(defn checkpoint-list "A session's workspace checkpoints." [rt id]
  (checkpoints/list-checkpoints (rt :dir) ((session-of rt id) :scope)))

(defn checkpoint-restore "Restore a session's workspace to a checkpoint." [rt id cp]
  (checkpoints/restore (rt :dir) ((session-of rt id) :scope) cp))

(defn crashes "Every recorded crash, oldest first." [rt]
  (tuple/slice (log/read-stream (rt :store) "crashes")))

(def continuation-prompt
  "The prompt that continues a turn a deliberate stop cut off (pa_core::session::revival)."
  "Prime Agent restarted after an update. Continue the interrupted task from the saved transcript and restored tool/kernel state. Inspect current state before retrying commands when needed.")

(defn shutdown
  ```Stop every session and close the store. With :continue-turns (a
  deliberate stop of the daemon) each root session's running task is
  settled as cut off and the continuation prompt is queued ahead of its
  queue, for the next daemon's revival to run; a subagent's turn is cut
  off with nothing queued.```
  [rt &named continue-turns]
  (ev/chan-close (rt :catalog-stop))
  (when continue-turns
    (eachp [id e] (rt :sessions)
      (when-let [[task] (get-in e [:lane :running])]
        (unless (log/get-key (rt :store) (string "rlm-ledger/" id))
          (log/put-key (rt :store) (string "task/" (task :id))
                       (merge task {:status "aborted" :error "cut off by the daemon's stop" :at (os/time)}))
          (def next-id (types/new-id "task"))
          (log/put-key (rt :store) (string "task/" next-id)
                       {:id next-id :session id :kind "prompt" :text continuation-prompt :status "queued"
                        :attempts 0 :at 0 :trust (task :trust) :source "daemon" :continuation true})))))
  (events/stop-all (rt :events))
  # Every root at once (each stops its own sub-agents).
  (concurrently |(stop-session rt $)
                (seq [[id e] :pairs (rt :sessions) :unless (get-in rt [:sessions (e :parent)])] id))
  (when-let [pool (rt :spares)] (spares/close pool))
  (bus/close-all (rt :bus))
  # What the worker holds gets one last, bounded delivery.
  (tm/shutdown (rt :telemetry))
  (log/close (rt :store)))
