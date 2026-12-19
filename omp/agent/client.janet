# The daemon's line client (`omp ask`, `omp sessions`) and what it shares
# with the rest of the CLI: option parsing, the turn options, showing protocol messages
# and sanitizing them for the terminal. It needs only the protocol's declaration
# (agent/protocol.janet over contracts.janet), JSON and the question syntax, so the host
# starts a client with just those files (main.odin CLIENT_FILES) instead of the whole
# agent: a client only relays one request and its replies.

(defn- data-dir [& parts]
  (def base (or (os/getenv "OMP_DATA")
                (string (assert (os/getenv "HOME") "HOME or OMP_DATA required") "/.omp/native")))
  (def dir (string/join [base ;parts] "/"))
  (var prefix "")
  (each part (string/split "/" dir)
    (set prefix (string prefix part "/"))
    (os/mkdir prefix))
  dir)

# --name value options followed by positional words.
(defn- parse-options [args names]
  (def options @{})
  (var i 0)
  (while (and (< i (length args)) (string/has-prefix? "--" (args i)))
    (def name (keyword (string/slice (args i) 2)))
    (assert (index-of name names) (string "unknown option " (args i)))
    (assert (< (+ i 1) (length args)) (string "missing value for " (args i)))
    (put options name (args (+ i 1)))
    (+= i 2))
  [options (array/slice args i)])

(defn- integer-option [options name default]
  (def value (if-let [v (options name)] (scan-number v) default))
  (assert (and (int? value) (pos? value)) (string "--" name " must be a positive integer"))
  value)

# [codepoint byte-length] of the UTF-8 sequence at i, or nil if it is invalid.
(defn- utf8-at [s i]
  (def b (s i))
  (def [n low] (cond (< b 0x80) [1 0] (< b 0xc2) [0 0] (< b 0xe0) [2 0x80]
                     (< b 0xf0) [3 0x800] (< b 0xf5) [4 0x10000] [0 0]))
  (cond
    (= n 1) [b 1]
    (or (= n 0) (> (+ i n) (length s))) nil
    (do
      (var cp (band b (case n 2 0x1f 3 0x0f 0x07)))
      (var ok true)
      (for k 1 n
        (def c (s (+ i k)))
        (if (= 0x80 (band c 0xc0)) (set cp (bor (blshift cp 6) (band c 0x3f))) (set ok false)))
      (when (and ok (>= cp low) (<= cp 0x10ffff) (not (<= 0xd800 cp 0xdfff))) [cp n]))))

(defn- escaped? [cp]
  (or (< cp 32) (<= 0x7f cp 0x9f) (<= 0x202a cp 0x202e) (<= 0x2066 cp 0x2069)))

# Text safe to write to a terminal: newlines stay, tabs become spaces, other C0/C1
# controls (ESC included), bidirectional overrides and invalid UTF-8 are shown escaped.
(defn tui-sanitize [s]
  (def out @"")
  (var i 0)
  (while (< i (length s))
    (def [cp n] (or (utf8-at s i) [nil 1]))
    (cond
      (nil? cp) (buffer/push out (string/format "\\x%02x" (s i)))
      (= cp 10) (buffer/push out "\n")
      (= cp 9) (buffer/push out "    ")
      (< cp 32) (buffer/push out "^" (string/from-bytes (+ cp 64)))
      (= cp 0x7f) (buffer/push out "^?")
      (escaped? cp) (buffer/push out (string/format "\\u%04x" cp))
      (buffer/push out (string/slice s i (+ i n))))
    (+= i n))
  (string out))

# An ask's question i (agent/daemon.janet "question" with :items), sanitized: its text, its
# numbered choices or cards and its recommended answer; and the hint for answering it in
# one line (agent/question.janet question-line: a choice by number or words, several separated by
# commas, '# note' after a choice, y/n, y/n/s per card).
(defn ask-item-text [message i]
  (def items (message :items))
  (def item (items i))
  (def out @[])
  (when (> (length items) 1) (array/push out (string "(" (+ i 1) "/" (length items) ")")))
  (array/push out (tui-sanitize (item :text)))
  (eachp [k c] (or (item :choices) [])
    (array/push out (tui-sanitize (string "  " (+ k 1) ") " (or (c :label) (c :value))
                                          (if (c :description) (string " - " (c :description)) "")))))
  (eachp [k card] (or (item :cards) [])
    (array/push out (tui-sanitize (string "  card " (+ k 1) ": " card))))
  (when-let [d (item :default)]
    (unless (empty? d) (array/push out (tui-sanitize (string "  (recommended: " (string/join d ", ") ")")))))
  (string/join out "\n"))

(defn ask-item-hint [item]
  (def empty (if (empty? (or (item :default) [])) "empty declines" "empty takes the recommended answer"))
  (case (item :kind)
    "single" (string "a number or your own words; '# note' adds a note (" empty ")")
    "multi" (string "numbers separated by commas; '# note' adds a note (" empty ")")
    "yes_no" (string "yes or no (" empty ")")
    "deck" (string "y, n or s for each card, in order (" empty ")")
    (string "your answer (" empty ")")))

# One typed line as the answer to question i of an ask: [:answer values note?],
# [:default] (empty line, recommended answer), [:decline] or [:error text].
(defn ask-item-line [message i line]
  (def item ((message :items) i))
  (if (empty? (string/trim line))
    (if (empty? (or (item :default) [])) [:decline] [:answer (item :default) nil])
    (let [parsed (question-line {:items (message :items)} i line)]
      (if (parsed :error) [:error (parsed :error)] [:answer (parsed :answer) (parsed :note)]))))

# The answer request to question message: nil declines; a string answers a confirmation
# (or a plain question); an ask's per-question values (a list of lists) answer it, with
# its notes.
(defn answer-request [message &opt values notes]
  (if (indexed? values)
    {:type "answer" :id (message :id) :answer (first values) :more (array/slice values 1) :notes notes}
    {:type "answer" :id (message :id) :answer values}))

# Shows a turn's protocol messages (agent/daemon.janet event-message): the answer on
# stdout, tool activity and the summary on stderr.
(defn- show [message]
  (case (message :type)
    "text" (do (prin (tui-sanitize (message :delta))) (flush))
    "tool" (eprint "\n[" (tui-sanitize (message :name)) "]")
    "tool-result" (let [text (or (message :text) "")
                        short (if (> (length text) 400) (string (string/slice text 0 400) " …") text)]
                    (eprint "[" (tui-sanitize (message :name)) (if (message :error) " failed" "") "] "
                            (tui-sanitize short)))
    "done" (let [u (message :usage)]
             (print)
             (def cost (get-in u [:cost :total]))
             (eprint "[" (message :status) "; tokens in " (u :input) " out " (u :output)
                     " cache " (u :cache-read) "/" (u :cache-write)
                     (if cost (string/format "; cost $%.4f" cost) "") "]")
             (when (message :error) (eprint "error: " (tui-sanitize (message :error)))))
    "error" (eprint "error: " (tui-sanitize (message :error)))
    # A daemon question (agent/daemon.janet): answered with one line on stdin; end of
    # input answers nothing (no_user for a confirmation, declined for an ask).
    "question" (if (message :items)
                 (do
                   (when (message :context) (eprint "\n" (tui-sanitize (message :context))))
                   (def answers @[])
                   (def notes @[])
                   (var declined false)
                   (eachp [i item] (message :items)
                     (unless declined
                       (eprin "\n" (ask-item-text message i) "\nAnswer, " (ask-item-hint item) ": ")
                       (var done false)
                       (while (not done)
                         (def line (file/read stdin :line))
                         (match (if line (ask-item-line message i (string/trimr line "\r\n")) [:decline])
                           [:decline] (do (set declined true) (set done true))
                           [:error why] (eprin "(" why ") Answer: ")
                           [:answer values note] (do (array/push answers values)
                                                   (when note (array/push notes {:item i :choice (first values) :note note}))
                                                   (set done true))))))
                   ((message :send) (if declined (answer-request message) (answer-request message answers notes))))
                 (do
                   (eprint "\n" (tui-sanitize (message :text))
                           (if (= "confirm" (message :kind)) "\nType yes to approve: " "\nAnswer: "))
                   (def line (file/read stdin :line))
                   ((message :send) (answer-request message (when (and line (not (empty? line))) (string/trimr line "\r\n"))))))
    "question-closed" (unless (= "answered" (message :status)) (eprint "[question " (message :status) "]"))
    "answer-refused" (eprint "answer refused: " (tui-sanitize (string (message :error))))
    nil))

(def- turn-option-names [:provider :model :session :steps :context-budget :access :web])
(def- local-option-names [;turn-option-names :restore-checkpoints])
# The fields of a daemon prompt request from these options. The step and context budgets
# are sent only when given, so the daemon's defaults apply otherwise.
(defn- prompt-fields [turn options]
  {:cwd (os/cwd) :provider (string (turn :provider)) :model (turn :model)
   :access (string (turn :access)) :web (turn :web)
   :steps (when (options :steps) (turn :steps))
   :context-budget (when (options :context-budget) (turn :context-budget))
   :restore-checkpoints (= "yes" (options :restore-checkpoints))})

# The options of a prompt, checked by the protocol's fields (agent/protocol.janet) before
# any request is made.
(defn- turn-config [options]
  {:provider (keyword (assert (options :provider) "--provider required"))
   :model (assert (options :model) "--model required")
   :session (contract-check session-field (or (options :session) "default"))
   :access (keyword (contract-check access-field (or (options :access) "shell")))
   :web (not= "no" (options :web))
   :steps (integer-option options :steps (prompt-defaults :steps))
   :context-budget (integer-option options :context-budget (prompt-defaults :context-budget))})

(defn- socket-path [options] (or (options :socket) (string (data-dir) "/daemon.sock")))

# Sends one request and calls on-message for each message until the request's reply (one
# of its kind's :replies in agent/protocol.janet) or an error. A question carries :send,
# which sends a request (an answer) on this connection.
# The connection is made natively (daemon_socket.odin: only this user's socket and daemon).
(defn daemon-request [path request on-message]
  (def conn (native/daemon-connect path))
  (defn send-request [r] (:write conn (string (json-encode r) "\n")))
  (def final ["error" ;(get-in daemon-requests [(request :type) :replies] [])])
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
          (when (index-of (message :type) final) (set last message)))
        (unless (:read conn 65536 pending) (error "the daemon closed the connection"))))
    last))

(defn- ask-command [args]
  (def [options words] (parse-options args [:socket :untrusted ;local-option-names]))
  (assert (not (empty? words)) "prompt required")
  (def turn (turn-config options))
  (def last (daemon-request (socket-path options)
                            (merge (prompt-fields turn options)
                                   {:type "prompt" :session (turn :session) :text (string/join words " ")
                                    :untrusted (options :untrusted)})
                            show))
  (if (and (= "done" (last :type)) (= "complete" (last :status))) 0 1))

(defn- sessions-command [args]
  (def [options _] (parse-options args [:socket]))
  (def reply (daemon-request (socket-path options) {:type "sessions"} show))
  (each s (or (reply :sessions) []) (print (tui-sanitize (string/format "%s  %s  %s" (s :name) (s :model) (s :cwd)))))
  (if (= "sessions" (reply :type)) 0 1))

(defn client-main [args]
  (try
    (case (first args)
      "ask" (ask-command (array/slice args 1))
      "sessions" (sessions-command (array/slice args 1))
      (error (string "not a client command: " (first args))))
    ([err] (eprint "error: " err) 1)))
