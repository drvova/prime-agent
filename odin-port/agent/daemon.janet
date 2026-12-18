# The daemon: keeps named agents (their context and their eval session) alive between
# prompts and serves turns to clients over a Unix socket that only the user can reach.
# Turns of different sessions run concurrently (model streams, cells and their native work
# all wait on the event loop); one session's turns and close take turns. Each model delta
# is written to the client as it arrives. A connection keeps being read while its requests
# run, so a client can answer questions and cancel. Protocol, one JSON object per line:
#   -> {"type":"prompt","session":s,"text":t,"cwd":dir,"provider":p,"model":m,
#       "access":"read|write|shell"?,"web":bool?,"restore-checkpoints":bool?,"untrusted":source?}
#      "untrusted" names the outside source of the text (e.g. a relayed webhook): the turn runs
#      untrusted (agent/assembly.janet; Rust's trust gate). A client can only lower trust.
#   <- {"type":"text","delta":s} {"type":"thinking","delta":s} {"type":"tool","name":s}
#      {"type":"tool-result","name":s,"text":s,"error":bool}
#      {"type":"question","id":q,"kind":"confirm"|"ask","text":s,"choices":[s]?}
#      {"type":"question-closed","id":q,"status":"answered"|"timed_out"|"no_user"|"cancelled"}
#      {"type":"done","status":s,"usage":{...},"error":s?}
#   -> {"type":"answer","id":q,"answer":s}  (on the prompt's connection; null declines an ask)
#                                   <- {"type":"answered","id":q} | {"type":"answer-refused",...}
#   -> {"type":"cancel","session":s} <- {"type":"cancel","session":s,"cancelled":bool}
#   -> {"type":"sessions"}          <- {"type":"sessions","sessions":[{name,cwd,model}]}
#   -> {"type":"close","session":s} <- {"type":"closed"}
# Session names, access and the working directory are validated here; the eval
# session's reach is enforced natively as everywhere else.
#
# Questions: in `serve` the native side yields a cell's question to host Janet instead of
# asking a terminal (store.odin questions_to_host). It is sent only to the connection
# whose prompt is running, under an unguessable id, and only an answer from that
# connection settles it; a confirmation is approved only by "yes", decided natively.
# Unanswered within the question timeout it settles as timed_out (a confirmation
# declines); a closed connection gives no_user and a cancel cancelled. Each session's
# turn asks its own client; a cancel reaches only the named session's turn (its eval
# sessions, subagents included, and its model streams; agent/assembly.janet).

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
  # config: {:registry :store :runtime :mcp :sessions-dir :checkpoints-dir :worktrees? :question-timeout?}
  # shared by every session. :turns holds one token channel per session name while a turn
  # or close of it runs.
  @{:config config :agents @{} :turns @{} :question-timeout (or (config :question-timeout) 300)})

(defn- session-name [request]
  (def name (request :session))
  (assert (and (string? name) (peg/match session-name-peg name)) "session names use lowercase letters, digits and dashes")
  name)

# One client connection: write sends a message to it; questions are the ids it may answer.
(defn daemon-connection [write]
  @{:write write :questions @{} :open true})

(defn- send [conn message]
  (when (conn :open)
    (try ((conn :write) message) ([_] (put conn :open false)))))

(defn- one-at-a-time [daemon name f]
  (unless (get-in daemon [:turns name]) (put (daemon :turns) name (ev/chan 1)))
  (def turn (get-in daemon [:turns name]))
  (ev/give turn true)
  (defer (ev/take turn) (f)))

# A cell chooses its question's timeout, but never below min-question-timeout (or the
# daemon's own question timeout, when that is shorter), and one turn asks at most
# max-turn-questions: a cell cannot flood its client with questions.
(def min-question-timeout 5)
(def max-turn-questions 32)

(defn- valid-ask? [q]
  (and (dictionary? q) (string? (q :text)) (<= 1 (length (q :text)) 2000)
       (or (nil? (q :choices))
           (and (indexed? (q :choices)) (<= 2 (length (q :choices)) 20) (all string? (q :choices))))
       (or (nil? (q :default)) (string? (q :default)))
       (or (nil? (q :timeout)) (and (number? (q :timeout)) (pos? (q :timeout))))))

# Asks the human at conn (the connection of the turn that asked) and waits; returns what
# the native side expects: for :confirm the answer text (only "yes" approves), for :ask
# the JSON reply the cell reads. asker is the turn's state: :answers is its open question.
(defn- ask-client [daemon asker conn kind text]
  (def q (when (= kind :ask) (try (json-decode text) ([_] nil))))
  (def outcome
    (cond
      (and (= kind :ask) (not (valid-ask? q))) [:refused "malformed question"]
      (>= (or (asker :asked) 0) max-turn-questions) [:refused "too many questions this turn"]
      (not (conn :open)) [:no-user]
      (let [id (string "q" (string/join (map |(string/format "%02x" $) (os/cryptorand 12))))
            answers (ev/chan 4)
            limit (daemon :question-timeout)
            wait (min limit (max (min min-question-timeout limit) (or (and q (q :timeout)) math/inf)))]
        (put asker :asked (+ 1 (or (asker :asked) 0)))
        (put (conn :questions) id answers)
        (put asker :answers answers)
        (send conn (if q
                     {:type "question" :id id :kind "ask" :text (q :text) :choices (q :choices)}
                     {:type "question" :id id :kind "confirm" :text text}))
        (def got (try (ev/with-deadline wait (ev/take answers)) ([_] [:timed-out])))
        (put (conn :questions) id nil)
        (put asker :answers nil)
        (send conn {:type "question-closed" :id id
                    :status (case (got 0) :answer "answered" :timed-out "timed_out" :no-user "no_user" "cancelled")})
        got)))
  (def [how answer] outcome)
  (if (= kind :confirm)
    (case how :answer answer :timed-out "timed_out" :no-user "no_user" "cancelled")
    (json-encode
      (case how
        :refused {:status "refused" :error answer}
        :answer (if (string? answer) {:status "answered" :answer answer} {:status "declined"})
        {:status (case how :timed-out "timed_out" :no-user "no_user" "cancelled")}))))

(defn- agent-for [daemon request]
  (def name (session-name request))
  (or (get-in daemon [:agents name])
      (let [access (keyword (or (request :access) "shell"))
            cwd (request :cwd)
            config (daemon :config)
            # The running turn's question hook (set per turn: the asking connection).
            asker @{}]
        (assert (index-of access [:none :read :write :shell]) "access must be none, read, write or shell")
        (assert (and (string? cwd) (= :directory (os/stat cwd :mode))) "cwd must be an existing directory")
        (assert (and (string? (request :provider)) (string? (request :model))) "provider and model are required")
        (def agent (open-agent (merge config
                                      {:provider (keyword (request :provider)) :model (request :model)
                                       :root cwd :access access :web (not= false (request :web))
                                       :log (string (config :sessions-dir) "/" name ".jdn")
                                       :checkpoints (when (config :checkpoints-dir) (string (config :checkpoints-dir) "/" name))
                                       :worktree-session name
                                       :restore-checkpoints (= true (request :restore-checkpoints))
                                       :ask (fn [kind text] (when-let [f (asker :ask)] (f kind text)))})))
        (put agent :cwd cwd)
        (put agent :asker asker)
        (put (daemon :agents) name agent)
        agent)))

# Handles one request from conn (daemon-connection); replies go to conn.
(defn daemon-handle [daemon request conn]
  (case (request :type)
    "prompt"
    (one-at-a-time daemon (session-name request)
      (fn []
        (def agent (agent-for daemon request))
        (def text (assert (request :text) "text is required"))
        (def untrusted (request :untrusted))
        (assert (or (nil? untrusted) (and (string? untrusted) (<= 1 (length untrusted) 200)))
                "untrusted names the outside source, 1 to 200 characters")
        (def asker (agent :asker))
        (put asker :running true)
        (put asker :asked 0)
        (put asker :ask (fn [kind question] (ask-client daemon asker conn kind question)))
        (def result (defer (do (put asker :running false) (put asker :ask nil))
                      ((agent :run) text |(when-let [m (event-message $)] (send conn m)) untrusted)))
        (send conn {:type "done" :status (string (result :status)) :usage (result :usage)
                    :error (get-in result [:failure :message])})))
    "answer"
    (let [id (request :id)
          answers (when (string? id) (get-in conn [:questions id]))]
      (if (and answers (or (nil? (request :answer)) (string? (request :answer))))
        (do (put (conn :questions) id nil)
          (ev/give answers [:answer (request :answer)])
          (send conn {:type "answered" :id id}))
        (send conn {:type "answer-refused" :id id
                    :error (if answers "an answer is a string" "no open question with this id on this connection")})))
    "cancel"
    (let [agent (get-in daemon [:agents (request :session)])
          asker (when agent (agent :asker))
          hit (truthy? (and asker (asker :running)))]
      (when hit
        ((agent :cancel))
        (when-let [answers (asker :answers)] (ev/give answers [:cancelled])))
      (send conn {:type "cancel" :session (request :session) :cancelled hit}))
    "sessions"
    (send conn {:type "sessions"
                :sessions (seq [[name agent] :pairs (daemon :agents)]
                            {:name name :cwd (agent :cwd) :model (get-in agent [:agent :model])})})
    "close"
    (one-at-a-time daemon (session-name request)
      (fn []
        (when-let [agent (get-in daemon [:agents (request :session)])]
          ((agent :close))
          (put (daemon :agents) (request :session) nil))
        (send conn {:type "closed"})))
    (error (string "unknown request type " (request :type)))))

# One request handled in this process (the in-process TUI): messages go to on-message;
# a question carries :send, which sends a request (an answer) on the same connection.
(defn daemon-local [daemon request on-message]
  (def conn (daemon-connection nil))
  (put conn :write (fn [m] (on-message (if (= "question" (m :type))
                                         (merge m {:send |(daemon-handle daemon $ conn)})
                                         m))))
  (try (daemon-handle daemon request conn)
    ([err] (on-message {:type "error" :error (string err)}))))

(defn daemon-close [daemon]
  (each agent (values (daemon :agents)) ((agent :close)))
  (table/clear (daemon :agents)))

(def- max-request (* 1024 1024))

# Each request runs in its own fiber, so the connection is read (answers, cancels) while
# a turn runs; writes are serialized. When the client goes, its open questions get no_user.
(defn- serve-connection [daemon stream]
  (def lock (ev/lock))
  (def conn (daemon-connection
              (fn [message] (ev/with-lock lock (:write stream (string (json-encode message) "\n"))))))
  (defer (do (put conn :open false)
           (each answers (values (conn :questions)) (ev/give answers [:no-user]))
           (:close stream))
    (def pending @"")
    (forever
      (def newline (string/find "\n" pending))
      (if newline
        (let [line (string/slice pending 0 newline)]
          (buffer/blit pending pending 0 (+ newline 1))
          (buffer/popn pending (+ newline 1))
          (ev/go (fn []
                   (try (daemon-handle daemon (json-decode line) conn)
                     ([err] (send conn {:type "error" :error (string err)}))))))
        (do
          (when (> (length pending) max-request)
            (send conn {:type "error" :error "request too large"})
            (break))
          (unless (:read stream 65536 pending) (break)))))))

# Listens on path (created user-only) until the process ends.
(defn daemon-serve [daemon path]
  (when (os/stat path) (os/rm path))
  # The socket is created user-only, so no other user can connect before it is served.
  (def previous (os/umask 8r077))
  (def server (try (net/listen :unix path) ([err] (os/umask previous) (error err))))
  (os/umask previous)
  (os/chmod path 8r600)
  (net/accept-loop server |(serve-connection daemon $)))

# Sends one request and calls on-message for each reply until the last one: done or error
# for a prompt, the first reply otherwise. A question carries :send, which sends a request
# (an answer) on this connection.
(defn daemon-request [path request on-message]
  (def conn (net/connect :unix path))
  (defn send-request [r] (:write conn (string (json-encode r) "\n")))
  (def final (when (= "prompt" (request :type)) ["done" "error"]))
  (defer (:close conn)
    (send-request request)
    (def pending @"")
    (var last nil)
    (while (nil? last)
      (if-let [newline (string/find "\n" pending)]
        (let [message (json-decode (string/slice pending 0 newline))]
          (buffer/blit pending pending 0 (+ newline 1))
          (buffer/popn pending (+ newline 1))
          (when (= "question" (message :type)) (put message :send send-request))
          (on-message message)
          (when (or (nil? final) (index-of (message :type) final)) (set last message)))
        (unless (:read conn 65536 pending) (error "the daemon closed the connection"))))
    last))
