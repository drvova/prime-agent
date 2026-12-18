# The daemon: keeps named agents (their context and their eval session) alive between
# prompts and serves turns to clients over a Unix socket that only the user can reach.
# Turns of different sessions run concurrently (model streams, cells and their native work
# all wait on the event loop); one session's turns and close take turns. Each model delta
# is written to the client as it arrives. Protocol, one JSON object per line:
#   -> {"type":"prompt","session":s,"text":t,"cwd":dir,"provider":p,"model":m,
#       "access":"read|write|shell"?,"web":bool?}
#   <- {"type":"text","delta":s} {"type":"thinking","delta":s} {"type":"tool","name":s}
#      {"type":"tool-result","name":s,"text":s,"error":bool}
#      {"type":"done","status":s,"usage":{...},"error":s?}
#   -> {"type":"sessions"}          <- {"type":"sessions","sessions":[{name,cwd,model}]}
#   -> {"type":"close","session":s} <- {"type":"closed"}
# Session names, access and the working directory are validated here; the eval
# session's reach is enforced natively as everywhere else.

(def- session-name-peg '(* (some (+ (range "az" "09") "-")) -1))

# A projection of turn events onto protocol messages (shared with the line client).
(defn event-message [event]
  (case (event :type)
    :text {:type "text" :delta (event :delta)}
    :thinking (when (event :delta) {:type "thinking" :delta (event :delta)})
    :tool-call (when (event :name) {:type "tool" :name (event :name)})
    :tool-result {:type "tool-result" :name (event :name) :error (truthy? (get-in event [:result :error]))
                  :text (text-of (get-in event [:result :content]))}
    nil))

(defn new-daemon [config]
  # config: {:registry :store :runtime :mcp :sessions-dir :checkpoints-dir} shared by every
  # session. Checkpoints are taken but not restored: the daemon has no way to ask the user.
  # :turns holds one token channel per session name while a turn or close of it runs.
  @{:config config :agents @{} :turns @{}})

(defn- session-name [request]
  (def name (request :session))
  (assert (and (string? name) (peg/match session-name-peg name)) "session names use lowercase letters, digits and dashes")
  name)

(defn- one-at-a-time [daemon name f]
  (unless (get-in daemon [:turns name]) (put (daemon :turns) name (ev/chan 1)))
  (def turn (get-in daemon [:turns name]))
  (ev/give turn true)
  (defer (ev/take turn) (f)))

(defn- agent-for [daemon request]
  (def name (session-name request))
  (or (get-in daemon [:agents name])
      (let [access (keyword (or (request :access) "shell"))
            cwd (request :cwd)
            config (daemon :config)]
        (assert (index-of access [:none :read :write :shell]) "access must be none, read, write or shell")
        (assert (and (string? cwd) (= :directory (os/stat cwd :mode))) "cwd must be an existing directory")
        (assert (and (string? (request :provider)) (string? (request :model))) "provider and model are required")
        (def agent (open-agent (merge config
                                      {:provider (keyword (request :provider)) :model (request :model)
                                       :root cwd :access access :web (not= false (request :web))
                                       :log (string (config :sessions-dir) "/" name ".jdn")
                                       :checkpoints (when (config :checkpoints-dir) (string (config :checkpoints-dir) "/" name))})))
        (put agent :cwd cwd)
        (put (daemon :agents) name agent)
        agent)))

(defn daemon-handle [daemon request reply]
  (case (request :type)
    "prompt"
    (one-at-a-time daemon (session-name request)
      (fn []
        (def agent (agent-for daemon request))
        (def result ((agent :run) (assert (request :text) "text is required")
                      |(when-let [m (event-message $)] (reply m))))
        (reply {:type "done" :status (string (result :status)) :usage (result :usage)
                :error (get-in result [:failure :message])})))
    "sessions"
    (reply {:type "sessions"
            :sessions (seq [[name agent] :pairs (daemon :agents)]
                        {:name name :cwd (agent :cwd) :model (get-in agent [:agent :model])})})
    "close"
    (one-at-a-time daemon (session-name request)
      (fn []
        (when-let [agent (get-in daemon [:agents (request :session)])]
          ((agent :close))
          (put (daemon :agents) (request :session) nil))
        (reply {:type "closed"})))
    (error (string "unknown request type " (request :type)))))

(defn daemon-close [daemon]
  (each agent (values (daemon :agents)) ((agent :close)))
  (table/clear (daemon :agents)))

(def- max-request (* 1024 1024))

(defn- serve-connection [daemon conn]
  (defer (:close conn)
    (def pending @"")
    (forever
      (def newline (string/find "\n" pending))
      (if newline
        (let [line (string/slice pending 0 newline)]
          (buffer/blit pending pending 0 (+ newline 1))
          (buffer/popn pending (+ newline 1))
          (defn reply [message] (:write conn (string (json-encode message) "\n")))
          (try (daemon-handle daemon (json-decode line) reply)
            ([err] (reply {:type "error" :error (string err)}))))
        (do
          (when (> (length pending) max-request)
            (:write conn (string (json-encode {:type "error" :error "request too large"}) "\n"))
            (break))
          (unless (:read conn 65536 pending) (break)))))))

# Listens on path (created user-only) until the process ends.
(defn daemon-serve [daemon path]
  (when (os/stat path) (os/rm path))
  # The socket is created user-only, so no other user can connect before it is served.
  (def previous (os/umask 8r077))
  (def server (try (net/listen :unix path) ([err] (os/umask previous) (error err))))
  (os/umask previous)
  (os/chmod path 8r600)
  (net/accept-loop server |(serve-connection daemon $)))

# Sends one request and calls on-message for each reply until a terminal one.
(defn daemon-request [path request on-message]
  (def conn (net/connect :unix path))
  (defer (:close conn)
    (:write conn (string (json-encode request) "\n"))
    (def pending @"")
    (var last nil)
    (while (nil? last)
      (if-let [newline (string/find "\n" pending)]
        (let [message (json-decode (string/slice pending 0 newline))]
          (buffer/blit pending pending 0 (+ newline 1))
          (buffer/popn pending (+ newline 1))
          (on-message message)
          (when (index-of (message :type) ["done" "sessions" "closed" "error"]) (set last message)))
        (unless (:read conn 65536 pending) (error "the daemon closed the connection"))))
    last))
