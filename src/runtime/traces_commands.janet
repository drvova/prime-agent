# The /traces command family on the daemon (pa-tui session_ui/share.rs over
# pa-core agent_traces): `session.traces {id command}` answers {:text} for
#   status (or nothing)   the sharing block: consent, credential, endpoint
#   on | enable           consent (agentTraces.enabled in the global
#                         settings), then the current session uploads; a
#                         missing credential asks for /traces login first
#   off | disable         consent withdrawn
#   preview               what an upload of this session would send
#   upload | upload-current  this session's transcript, now
#   upload-all            every saved session, behind the shared rate gate;
#                         progress on runtime/traces {:completed :total};
#                         one sweep at a time, ended by `cancel`
#   cancel                stops a running sweep starting new uploads
#   login                 the browser login (src/traces_login.janet) on its
#                         own task: its progress, URL and outcome are
#                         `notify` lines on the session's stream
#   login <key>           checks the key's agent trace access and keeps it
#                         as the traces credential (auth.json); a browser
#                         login still waiting is stopped
# Turning consent on re-arms continuous delivery: the session is noted
# again, so what it saved while sharing was off is delivered.

(import ../agent_traces :as traces)
(import ../traces_login :as traces-login)
(import ../auth :as auth)
(import ../settings :as settings)
(import ./bus :as bus)
(import ./session_stream :as session-stream)
(import ./entries :as entries)

(def usage "The family's usage line."
  "Usage: /traces [status|on|off|preview|upload|upload-current|upload-all|cancel|login [key]]")

(defn- log-path [rt] (string (rt :dir) "/logs/agent-traces.log"))

(defn- upload-current [rt id scope]
  (traces/upload (rt :store) id :scope scope :auth-path (auth/auth-path (rt :dir))
                 :require-enabled false :agent-dir (rt :dir) :http-put (rt :traces-http-put)))

(defn- command [rt id text]
  (def s (or (get (entries/live rt id) :session) (errorf "no open session %s" id)))
  (def scope (s :scope))
  (def words (filter |(not (empty? $)) (string/split " " (string/trim (or text "")))))
  (def word (string/ascii-lower (get words 0 "")))
  (def auth-path (auth/auth-path (rt :dir)))
  (case word
    "" (traces/status-text (traces/enabled? (rt :dir) (scope :cwd)) (get (traces/credential scope auth-path) :label)
                           id (traces/base-url scope))
    "status" (command rt id "")
    "off" (do (settings/set-global (settings/open (rt :dir) :cwd (scope :cwd)) "agentTraces.enabled" false)
            "Trace sharing disabled.")
    "disable" (command rt id "off")
    "on" (if (nil? (traces/credential scope auth-path))
           "Trace sharing needs a Prime API key. Run /traces login <key>, then /traces on."
           (do
             (settings/set-global (settings/open (rt :dir) :cwd (scope :cwd)) "agentTraces.enabled" true)
             (traces/note (rt :store) id scope)
             (def r (upload-current rt id scope))
             (string "Trace sharing enabled. "
                     (if (index-of (r :status) [:no-session :empty-session])
                       "Current session will upload after the first assistant response."
                       (traces/outcome-text r (log-path rt))))))
    "enable" (command rt id "on")
    "preview" (let [p (traces/preview (rt :store) id scope)]
                (case (p :status)
                  :no-session "Trace preview is unavailable until the current session has a persisted assistant response."
                  :empty-session "The current trace is empty."
                  :invalid-session (string "Trace preview failed: " (p :message) ".")
                  (string "Trace preview\n\nSession: " (p :session-id) "\nTrace: " (p :trace-id)
                          (if (p :parent-id) (string "\nParent session: " (p :parent-id)) "")
                          "\nSize: " (traces/thousands (p :size)) " of " (traces/thousands (p :max-bytes)) " bytes"
                          (if (p :uploadable) "" " (too large to upload)")
                          "\nEndpoint: " (p :endpoint)
                          (if (p :git-repo) (string "\nGit: " (p :git-repo) " " (or (p :git-commit) "")) "")
                          "\n\n" (p :content-preview))))
    "upload" (if (nil? (traces/credential scope auth-path))
               "Trace sharing needs a Prime API key. Run /traces login."
               (traces/outcome-text (upload-current rt id scope) (log-path rt)))
    "upload-current" (command rt id "upload")
    "upload-all"
    (cond
      (nil? (traces/credential scope auth-path)) "Trace sharing needs a Prime API key. Run /traces login."
      (rt :traces-sweep) "A trace upload is already running. Cancel it before starting another."
      (let [cancel @{:cancelled false}]
        (put rt :traces-sweep cancel)
        (defer (put rt :traces-sweep nil)
          (traces/upload-all-text
            (traces/upload-all (rt :store) :scope scope :agent-dir (rt :dir) :http-put (rt :traces-http-put)
                               :gate (rt :traces-gate) :cancel cancel
                               :on-progress (fn [done total]
                                              (bus/publish (rt :bus) "runtime/traces" {:completed done :total total})))
            (log-path rt)))))
    "cancel" (if-let [sweep (rt :traces-sweep)]
               (do (put sweep :cancelled true) "Cancelling the trace upload.")
               "No trace upload is running.")
    "login" (if-let [key (get words 1)]
              (do
                # The pasted key wins the race with a browser login still waiting.
                (when-let [waiting (rt :traces-login)]
                  (put waiting :pasted true)
                  (ev/cancel (waiting :fiber) "a key was pasted"))
                (traces-login/paste scope (rt :dir) key))
              (if (rt :traces-login)
                "A Prime Agent Traces login is already waiting: finish it in the browser, or paste a key with /traces login <key>."
                (let [login @{}
                      # Once a pasted key ended it, the login tells nothing more
                      # (its cancellation reaches the browser flow as a failure).
                      notify |(unless (login :pasted) (session-stream/publish rt id {:type "notify" :text $}))]
                  (put rt :traces-login login)
                  (put login :fiber
                       (ev/go (fn []
                                (defer (put rt :traces-login nil)
                                  (def [ok outcome] (protect (traces-login/browser scope (rt :dir) notify
                                                                                   :poll-ms (rt :traces-poll-ms))))
                                  # A pasted key ended it: the paste's answer is the outcome.
                                  (notify (if ok outcome (string "Failed to login to " traces-login/provider-name ": " outcome)))))
                              nil (ev/chan 1)))
                  "Starting Prime Agent Traces login...")))
    usage))

(def methods
  "The /traces method."
  @{"session.traces"
    (fn [rt conn p] {:text (command rt (or (p :id) (error "missing parameter id")) (p :command))})})
