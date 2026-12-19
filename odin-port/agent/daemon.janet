# The daemon: keeps named agents (their context and their eval session) alive between
# prompts and serves turns to clients over a Unix socket that only the user can reach.
# Turns of different sessions run concurrently (model streams, cells and their native work
# all wait on the event loop); one session's turns and close take turns. Each model delta
# is written to the client as it arrives. A connection keeps being read while its requests
# run, so a client can answer questions and cancel. Protocol, one JSON object per line:
#   -> a prompt: prompt-request below (its declaration is its validation)
#   <- {"type":"text","delta":s} {"type":"thinking","delta":s} {"type":"tool","name":s}
#      {"type":"tool-result","name":s,"text":s,"error":bool}
#      {"type":"question","id":q,"kind":"confirm"|"ask","text":s,"choices":[s]?,
#       "items":[{"key"?,"text","kind":"text"|"single"|"multi"|"yes_no"|"deck","choices"?:
#       [{"value","label"?,"description"?}],"cards"?,"default"?}]?,"context":s?}
#      (an ask: its questions; text and choices repeat the first one's)
#      {"type":"question-closed","id":q,"status":"answered"|"timed_out"|"no_user"|"cancelled"}
#      {"type":"done","status":s,"usage":{...},"error":s?}
#      {"type":"notify","message":s,"level":"info"|"success"|"warning"|"error"} (a cell's
#      agent-send :to 'user, shown to the client whose turn runs)
#   -> {"type":"answer","id":q,"answer":s}  (on the prompt's connection; null declines an ask)
#      an ask's answer is the first question's value(s) (a string or a list), "more" the
#      others' in order and "notes" [{"item","choice","note"}]; checked natively, a reply
#      that does not fit the question is refused and the question stays open
#                                   <- {"type":"answered","id":q} | {"type":"answer-refused",...}
#   -> compact-request below (Rust's /compact, session.compact): once no turn of that open
#      session runs, its history is summarized now <- {"type":"compaction",...} messages,
#      then {"type":"done","status":"compacted"|"skipped"|"failed","usage":{...},"error":s?}
#   -> {"type":"cancel","session":s} <- {"type":"cancel","session":s,"cancelled":bool}
#   -> {"type":"history","session":s} <- {"type":"history","session":s,"total":n,
#      "entries":[{"kind":"user"|"text"|"tool","text":s,"name":s?,"error":bool?}]}: a bounded,
#      sanitized summary of that session's transcript (open, or its durable log)
#   -> {"type":"sessions"}          <- {"type":"sessions","sessions":[{name,cwd,model}]}
#   -> {"type":"close","session":s} <- {"type":"closed"}
# Session names, access and the working directory are validated here; the eval
# session's reach is enforced natively as everywhere else.
#
# Questions: under every command that runs cells (serve, and run, chat and tui, whose
# daemon is in process: daemon-local) the native side yields a cell's question to host
# Janet (store.odin questions_to_host). It is sent only to the connection
# whose prompt is running, under an unguessable id, and only an answer from that
# connection settles it; a confirmation is approved only by "yes", decided natively.
# Unanswered within the question timeout it settles as timed_out (a confirmation
# declines); a closed connection gives no_user and a cancel cancelled. Each session's
# turn asks its own client; a cancel reaches only the named session's turn (its eval
# sessions, subagents included, also those running on after their turn, and its model
# streams; agent/assembly.janet).

# A projection of turn events onto protocol messages (shared with the line client).
(defn event-message [event]
  (case (event :type)
    :text {:type "text" :delta (event :delta)}
    :thinking (when (event :delta) {:type "thinking" :delta (event :delta)})
    :tool-call (when (event :name) {:type "tool" :name (event :name)})
    :tool-result {:type "tool-result" :name (event :name) :error (truthy? (get-in event [:result :error]))
                  :text (text-of (get-in event [:result :content]))}
    # A summarizing compaction (agent/loop.janet compact).
    :compaction {:type "compaction" :status (string (event :status)) :reason (string (event :reason))
                 :tokens-before (event :tokens-before) :error (event :error)}
    nil))

(var- session-service nil)

# Rust's run slots (pa-runtime subagents/slots.rs, subagentMaxConcurrent): at most this many
# children's tasks run at once daemon-wide, at every depth; the rest queue, first come first
# served. A client's session never takes one, and a child gives its slot back while it waits
# on others (agent/assembly.janet slot-released).
(def- run-slots-max 16)

(defn new-daemon [config]
  # config: {:registry :store :runtime :mcp :sessions-dir :checkpoints-dir :worktrees? :question-timeout?
  # :roots? :resting-children-max? :subagent-max-concurrent?} shared by every session (:roots false: a cell's rlm-spawn
  # :root is refused, as under `run`, whose process ends with its turn). :agents holds the
  # open sessions by key: a client's by its name, a child's by its parent's key, "/" and its
  # id. :turns holds one token channel per session key while a turn or close of it runs.
  # :resting holds the keys of the children's sessions at rest, least recently settled first,
  # and :slots the children's run slots (session-service; :subagent-max-concurrent, default
  # 16, 0 for no cap).
  (def daemon @{:config config :agents @{} :turns @{} :resting @[] :evict @{}
                :slots @{:free (or (config :subagent-max-concurrent) run-slots-max) :queue @[]}
                :question-timeout (or (config :question-timeout) 300)})
  (put daemon :service (session-service daemon))
  daemon)

(defn- session-name [request] (checked-session-name (request :session)))

# A field check that raises its own error (contract-decode's is only "invalid field").
(defn- must [ok? why] (fn [v] (assert (ok? v) why) true))
(defn- positive-int [why] (must |(and (int? $) (pos? $)) why))

(def- default-context-budget 100000)

# A prompt (agent/client.janet prompt-fields builds one), decoded with contract-decode.
# cwd, provider, model, access, web and restore-checkpoints apply when the prompt creates
# the session (over the settings of its cwd: agent/settings.janet session-choice; without
# provider and model, defaultProvider/defaultModel choose them); steps and context-budget
# apply to this turn.
(def prompt-request
  [[:type |(= "prompt" $) true]
   [:session |(checked-session-name $) true]
   [:text :string true]
   [:cwd :string false "the session's working directory, an existing directory"]
   [:provider :string false]
   [:model :string false]
   [:access |(checked-access-level $ "access") false
    "the cells' reach (agent/client.janet access-levels); default shell"]
   [:web :boolean false "whether cells reach the web; default true"]
   [:restore-checkpoints :boolean false]
   [:untrusted (must |(and (string? $) (<= 1 (utf8-length $) 200)) "untrusted names the outside source, 1 to 200 characters")
    false (string "the outside source of the text (e.g. a relayed webhook): the turn runs untrusted "
                  "(agent/assembly.janet, Rust's trust gate); a client can only lower trust")]
   [:steps (positive-int "steps must be a positive integer") false "this turn's model calls" default-turn-steps]
   [:context-budget (positive-int "context-budget must be a positive integer") false
    "this turn's context budget; default the session's (the settings' compaction, else 100000)"]
   [:reasoning |(checked-thinking-level $ "reasoning") false
    (string "the session's thinking level from this turn on (Rust's --thinking; off for none, the "
            "provider's default); without it the session keeps its level, a new one defaultThinkingLevel")]
   [:settle :boolean false
    (string "after the turn, drive the session to rest (Rust's print mode, `run`): until no child of it "
            "runs, each notice they leave is taken in a turn streamed here, and a second done (their "
            "usage) follows when one ran")]])

# A user's /compact of an open session: instructions (optional) focus the summary, as Rust's.
(def compact-request
  [[:type |(= "compact" $) true]
   [:session |(checked-session-name $) true]
   [:instructions (must |(and (string? $) (<= (utf8-length $) 16384)) "instructions must be a string of at most 16,384 characters")
    false "what the summary should focus on (Rust's /compact instructions)"]])

# One client connection: write sends a message to it; questions are the ids it may answer;
# :user is whether a human is still there to answer them (user-gone).
(defn daemon-connection [write]
  @{:write write :questions @{} :open true :user true})

# Nobody answers at conn any more (its client went, or its input ended): its open questions
# and every later one settle no_user.
(defn- user-gone [conn]
  (put conn :user false)
  (each open (values (conn :questions)) (ev/give (open :answers) [:no-user])))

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

# Asks the human at conn (the connection of the turn that asked) and waits; returns what
# the native side expects: for :confirm the answer text (only "yes" approves), for :ask a
# settlement {status, answer?, more?, notes?} that the native side checks again against
# the question the cell asked (question.odin). text is, for :ask, the question as the
# native side normalized it. asker is the turn's state: :answers is its open question.
(defn- ask-client [daemon asker conn kind text]
  (def q (when (= kind :ask) (json-decode text)))
  (def outcome
    (cond
      (>= (or (asker :asked) 0) max-turn-questions) [:refused "too many questions this turn"]
      (not (and (conn :open) (conn :user))) [:no-user]
      (let [id (string "q" (string/join (map |(string/format "%02x" $) (os/cryptorand 12))))
            answers (ev/chan 4)
            limit (daemon :question-timeout)
            wait (min limit (max (min min-question-timeout limit) (or (and q (q :timeout)) math/inf)))]
        (put asker :asked (+ 1 (or (asker :asked) 0)))
        (put (conn :questions) id {:answers answers :kind kind :question text})
        (put asker :answers answers)
        (send conn (if q
                     (let [items (q :items) first-item (first items)]
                       {:type "question" :id id :kind "ask" :text (first-item :text)
                        :choices (when (one? (length items)) (when-let [cs (first-item :choices)] (map |($ :value) cs)))
                        :items items :context (q :context)})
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
        :answer (if (nil? (answer :answer)) {:status "declined"} (merge {:status "answered"} answer))
        {:status (case how :timed-out "timed_out" :no-user "no_user" "cancelled")}))))

# A client's answer to an open question: for a confirmation a string (or null), for an
# ask {answer, more?, notes?} checked natively against the question (native/ask-check), so
# an answer that does not fit is refused and the question stays open. null declines.
(defn- answer-fits [open request]
  (def answer (request :answer))
  (cond
    (= :confirm (open :kind)) (if (or (nil? answer) (string? answer)) nil "an answer is a string")
    (nil? answer) nil
    (native/ask-check (open :question)
                      (json-encode {:answer answer :more (request :more) :notes (request :notes)}))))

# Rust's rlm.create_session (set below, after daemon-handle): a cell's rlm-spawn :root.
(var- create-root nil)

# One turn of an open session, run while its turn token is held (one-at-a-time): a client's
# prompt, a wake, a child's task. prompt nil takes the notices and messages waiting (nothing
# when none is: the result is nil); with settle the session is then driven to rest (its
# children finish and what they leave is taken in turns of its own). on-done sees each
# result. [result woken].
(defn- session-turns [agent prompt &named on-event untrusted settle on-done]
  (def asker (agent :asker))
  (put asker :running true)
  (defer (do (put asker :running false) (put asker :ask nil) (put asker :notify nil))
    (def result ((agent :run) prompt on-event untrusted))
    (when (and result on-done) (on-done result))
    (def woken (when settle ((agent :settle) on-event)))
    (when (and woken on-done) (on-done woken))
    [result woken]))

# A child's notice reached the session (Rust wakes a root for the rows delivered to it):
# once no turn of it runs, a turn of its own takes what notices are still waiting (none:
# nothing runs). Nobody is connected to it, so its questions get no_user; its transcript
# is the session's (history). A wake asked for before a cancel of the session (its cancel
# generation moved since), or once its last turn was untrusted, runs nothing: the notices
# wait for the owner's next turn.
(defn- wake-session [daemon name]
  (def woken (get-in daemon [:agents name]))
  (def generation (when woken ((woken :cancel-generation))))
  (ev/go (fn []
           (try (one-at-a-time daemon name
                  (fn []
                    (when-let [agent (get-in daemon [:agents name])]
                      (when (and (= agent woken) (= generation ((agent :cancel-generation)))
                                 (not ((agent :last-turn-untrusted))))
                        (session-turns agent nil)))))
             ([_] nil)))))

# Opens a session of the service under key (agent/assembly.janet open-agent on config) and
# keeps it: its questions go to whichever client's turn runs (the asker), a notice or
# message reaching it calls on-notice (default: the daemon's wake), and its children are
# sessions of this service too (config :service). Every session, a client's or a child's,
# is opened here.
(defn open-session [daemon key config &opt on-notice]
  # The running turn's question hook (set per turn: the asking connection).
  (def asker @{})
  (def agent (open-agent (merge config {:session-key key :service (daemon :service)
                                        :on-notice (or on-notice (fn [] (wake-session daemon key)))
                                        :ask (fn [kind text] (when-let [f (asker :ask)] (f kind text)))
                                        :notify (fn [message level] (when-let [f (asker :notify)] (f message level)))})))
  (put agent :asker asker)
  (put agent :cwd (config :root))
  (put (daemon :agents) key agent)
  agent)

# The open session a decoded prompt-request names, else one opened for it.
(defn- agent-for [daemon request]
  (def name (request :session))
  (or (get-in daemon [:agents name])
      (let [access (keyword (or (request :access) "shell"))
            cwd (request :cwd)
            config (daemon :config)]
        (assert (and (string? cwd) (= :directory (os/stat cwd :mode))) "cwd must be an existing directory")
        (def choice (session-choice cwd (config :registry)
                                    {:provider (request :provider) :model (request :model)
                                     :reasoning (checked-thinking-level (request :reasoning) "reasoning")}))
        (def agent (open-session daemon name
                                 (merge config choice
                                        {:root cwd :access access :web (not= false (request :web))
                                         :log (string (config :sessions-dir) "/" name ".jdn")
                                         :checkpoints (when (config :checkpoints-dir) (string (config :checkpoints-dir) "/" name))
                                         :worktree-session name
                                         :restore-checkpoints (= true (request :restore-checkpoints))
                                         :create-root (unless (= false (config :roots)) (fn [spec] (create-root daemon spec)))})))
        # The session's context budget when a turn names none (false: no eviction).
        (put agent :context-budget (if (nil? (choice :context-budget)) default-context-budget (choice :context-budget)))
        agent)))

# What a session's children need of the service (config :service, agent/assembly.janet
# child-task): :open a child's session under its key (on-notice: its parent's retask;
# on-evict: its parent's close of it), :turn runs its task through the same turn path as a
# client's prompt with settle (its turn token, its turn, then driven to rest) and :close
# closes it, returning the usage no turn billed.
# A settled child's session stays open (its cell definitions kept for a retask), but each
# holds a worker, at every depth: at most resting-children-max (daemon config
# :resting-children-max) of them stay open daemon-wide. Past that the least recently
# settled one is closed through its parent (on-evict), as when it leaves the roster: its
# history and record stay, and a retask reopens it from its files as after a restart (its
# cell definitions are gone).
(def- resting-children-max 16)
(var- give-slot nil)

(defn- forget-resting [daemon key]
  (def at (index-of key (daemon :resting)))
  (when at (array/remove (daemon :resting) at)))

# A run slot for holder (a child's record), once one is free: true, or false when holder is
# stopped first (stop-child gives :stop to its :slot-wait), which gives up its place in the
# queue (a slot granted meanwhile goes on to the next). No cap: true at once.
(defn- take-slot [daemon holder]
  (def slots (daemon :slots))
  (def capped (pos? (or (get-in daemon [:config :subagent-max-concurrent]) run-slots-max)))
  (cond
    (not capped) true
    (holder :stop) false
    (pos? (slots :free)) (do (put slots :free (- (slots :free) 1)) true)
    (let [waiter (ev/chan 2)]
      (array/push (slots :queue) waiter)
      (put holder :slot-wait waiter)
      (def got (defer (put holder :slot-wait nil) (ev/take waiter)))
      (if (= true got)
        true
        (do
          (if-let [at (index-of waiter (slots :queue))]
            (array/remove (slots :queue) at)
            # Granted after the stop: the slot goes on.
            (give-slot daemon))
          false)))))

# A slot given back: to the first in the queue, else free.
(set give-slot
  (fn [daemon]
    (def slots (daemon :slots))
    (if (empty? (slots :queue))
      (put slots :free (+ 1 (slots :free)))
      (let [next-waiter (first (slots :queue))]
        (array/remove (slots :queue) 0)
        (ev/give next-waiter true)))))

(set session-service
  (fn [daemon]
    (def most (or (get-in daemon [:config :resting-children-max]) resting-children-max))
    {:take-slot (fn [holder] (take-slot daemon holder))
     :give-slot (fn [] (give-slot daemon))
     # The clients' open sessions, by name (job-list :kind "agents": a top-level session's
     # fellow roots, as Rust's roster lists them).
     :roots (fn [] (seq [key :in (sort (filter session-name? (keys (daemon :agents))))] (get-in daemon [:agents key])))
     :open (fn [key config on-notice &opt on-evict]
             (put (daemon :evict) key on-evict)
             (open-session daemon key config on-notice))
     :turn (fn [key prompt]
             (forget-resting daemon key)
             (def [ok result]
               (protect
                 (one-at-a-time daemon key
                   (fn []
                     (def agent (get-in daemon [:agents key]))
                     (assert agent "the session was closed")
                     (session-turns agent prompt :settle true)))))
             (when (get-in daemon [:agents key])
               (forget-resting daemon key)
               (array/push (daemon :resting) key))
             (while (> (length (daemon :resting)) most)
               (def oldest (first (daemon :resting)))
               (array/remove (daemon :resting) 0)
               (when-let [evict (get-in daemon [:evict oldest])] (try (evict) ([_] nil))))
             (if ok result (error result)))
     :close (fn [key]
              (forget-resting daemon key)
              (put (daemon :evict) key nil)
              (when-let [agent (get-in daemon [:agents key])]
                (put (daemon :agents) key nil)
                (def turns (get-in daemon [:turns key]))
                (when (and turns (zero? (ev/count turns))) (put (daemon :turns) key nil))
                ((agent :close))))}))

# The transcript summary of the session the client names (context.janet history-summary):
# the open session's history, else its durable log read without opening it; nothing of any
# other session. Every text is sanitized for the terminal here.
(defn- session-history [daemon name]
  (def ctx (if-let [agent (get-in daemon [:agents name])]
             (agent :context)
             (let [dir (get-in daemon [:config :sessions-dir])
                   log (when dir (string dir "/" name ".jdn"))]
               (when (and log (os/stat log)) (try (open-context log) ([_] nil))))))
  (def summary (if ctx (history-summary ctx) {:rows [] :total 0}))
  {:session name :total (summary :total)
   :entries (map (fn [row] (merge row {:text (tui-sanitize (row :text))
                                       :name (when (row :name) (tui-sanitize (row :name)))}))
                 (summary :rows))})

# Handles one request from conn (daemon-connection); replies go to conn.
(defn daemon-handle [daemon request conn]
  (case (request :type)
    "prompt"
    (let [request (contract-decode prompt-request request)]
      (one-at-a-time daemon (request :session)
        (fn []
          (def agent (agent-for daemon request))
          (def reasoning (checked-thinking-level (request :reasoning) "reasoning"))
          (when reasoning (put (agent :agent) :reasoning (unless (= :off reasoning) reasoning)))
          (def asker (agent :asker))
          (put (agent :agent) :budget (request :steps))
          (put (agent :agent) :context-budget (or (request :context-budget) (agent :context-budget)))
          (put asker :asked 0)
          (put asker :ask (fn [kind question] (ask-client daemon asker conn kind question)))
          # A cell's ping to the user (agent-send :to 'user): shown to the client whose turn
          # runs, while a human is there to see it.
          (put asker :notify (fn [message level]
                               (when (and (conn :open) (conn :user))
                                 (send conn {:type "notify" :message message :level level})
                                 true)))
          (session-turns agent (request :text) :untrusted (request :untrusted) :settle (request :settle)
                         :on-event (fn [event] (when-let [m (event-message event)] (send conn m)))
                         :on-done (fn [result]
                                    (send conn {:type "done" :status (string (result :status)) :usage (result :usage)
                                                :error (get-in result [:failure :message])}))))))
    "compact"
    (let [request (contract-decode compact-request request)
          name (request :session)]
      (one-at-a-time daemon name
        (fn []
          (if-let [agent (get-in daemon [:agents name])
                   asker (agent :asker)]
            (let [r (defer (put asker :running false)
                      (put asker :running true)
                      ((agent :compact) (request :instructions)
                        (fn [event] (when-let [m (event-message event)] (send conn m)))))]
              (send conn {:type "done" :status (cond (r :first-kept) "compacted" (r :skipped) "skipped" "failed")
                          :usage (or (r :usage) (usage)) :error (or (r :skipped) (r :failed))}))
            (send conn {:type "done" :status "skipped" :usage (usage)
                        :error (string "no open session " name ": send it a prompt first")})))))
    "answer"
    (let [id (request :id)
          open (when (string? id) (get-in conn [:questions id]))
          refusal (if open (answer-fits open request) "no open question with this id on this connection")]
      (if refusal
        (send conn {:type "answer-refused" :id id :error refusal})
        (do (put (conn :questions) id nil)
          (ev/give (open :answers) [:answer (if (= :confirm (open :kind))
                                              (request :answer)
                                              {:answer (request :answer) :more (request :more) :notes (request :notes)})])
          (send conn {:type "answered" :id id}))))
    "cancel"
    # It reaches the session's running turn and its children, also those running on after
    # their turn.
    # Named like every request's session: a client's, never a child's key (a child is its
    # parent's to stop: job-cancel, or this session's cancel).
    (let [agent (get-in daemon [:agents (session-name request)])
          asker (when agent (agent :asker))
          hit (truthy? (and asker (or (asker :running) (pos? ((agent :children-running))))))]
      (when hit
        ((agent :cancel))
        (when-let [answers (asker :answers)] (ev/give answers [:cancelled])))
      (send conn {:type "cancel" :session (request :session) :cancelled hit}))
    "history"
    (send conn (merge {:type "history"} (session-history daemon (session-name request))))
    "sessions"
    # Clients' sessions: a child's is its parent's (job-list :kind "agents").
    (send conn {:type "sessions"
                :sessions (seq [[name agent] :pairs (daemon :agents) :when (session-name? name)]
                            {:name name :cwd (agent :cwd) :model (get-in agent [:agent :model])})})
    "close"
    (one-at-a-time daemon (session-name request)
      (fn []
        (when-let [agent (get-in daemon [:agents (request :session)])]
          ((agent :close))
          (put (daemon :agents) (request :session) nil))
        (send conn {:type "closed"})))
    (error (string "unknown request type " (request :type)))))

# A resident top-level session started by a depth-0 session's cell (Rust's rlm-spawn root:,
# daemon/handlers/roots.rs): created like a client's, with the creator's provider, access
# and web reach and a working directory the creator resolved (inside its root or one of its
# worktrees), then prompted in the background; nobody is connected to answer its questions
# (no_user) until a client attaches to it by name. spec: {:prompt :name? :model :reasoning?
# :cwd :provider :access :web}.
(set create-root
  (fn [daemon spec]
    (def name (or (spec :name) (string "root-" (string/join (map |(string/format "%02x" $) (os/cryptorand 4))))))
    (assert (session-name? name) "rlm-spawn: a root session's name uses lowercase letters, digits and dashes")
    (assert (nil? (get-in daemon [:agents name])) (string "rlm-spawn: a session named " name " already exists"))
    (def request (contract-decode prompt-request
                                  {:type "prompt" :session name :text (spec :prompt) :cwd (spec :cwd)
                                   :provider (string (spec :provider)) :model (spec :model)
                                   :access (string (spec :access)) :web (truthy? (spec :web))}))
    (def agent (agent-for daemon request))
    (put (agent :agent) :reasoning (spec :reasoning))
    (def conn (daemon-connection (fn [_] nil)))
    (put conn :open false)
    (put conn :user false)
    (ev/go (fn [] (try (daemon-handle daemon request conn) ([_] nil))))
    {:active-session-id name :session-id name :name name :model (spec :model)
     :session-file (string (get-in daemon [:config :sessions-dir]) "/" name ".jdn")}))

# One request handled in this process (run, chat, the in-process TUI): messages go to
# on-message; a question carries :send, which sends a request (an answer) on the same
# connection, and :no-user, which says nobody will answer at it (user-gone).
(defn daemon-local [daemon request on-message]
  (def conn (daemon-connection nil))
  (put conn :write (fn [m] (on-message (if (= "question" (m :type))
                                         (merge m {:send |(daemon-handle daemon $ conn)
                                                   :no-user |(user-gone conn)})
                                         m))))
  (try (daemon-handle daemon request conn)
    ([err] (on-message {:type "error" :error (string err)}))))

# Clients' sessions close first (each closes its children's), then any child's still open.
(defn daemon-close [daemon]
  # The catalog refresh its process started (agent/cli.janet) ends with the service.
  (when-let [catalog (get-in daemon [:config :catalog])] (stop-catalog-refresh catalog))
  (each name (filter session-name? (keys (daemon :agents)))
    (when-let [agent (get-in daemon [:agents name])]
      (put (daemon :agents) name nil)
      ((agent :close))))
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
           (user-gone conn)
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
