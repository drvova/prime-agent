# The daemon's line client (`prime-odin ask`, `prime-odin sessions`; `run` and `chat` show
# their in-process daemon's turns with the same line-display) and what it shares with the
# rest of the CLI, the daemon and the TUI: the request vocabulary (thinking levels, access
# levels, session names), the option table and parsing, the turn options, reading stdin,
# showing protocol messages and sanitizing them for the terminal. It needs only agent/json.janet, so the host
# starts a client with just these two files (main.odin CLIENT_COMMANDS) instead of the
# whole agent: a client only relays one request and its replies.

(defn- data-dir [& parts]
  (def base (or (os/getenv "PRIME_DATA")
                (string (assert (os/getenv "HOME") "HOME or PRIME_DATA required") "/.local/share/prime")))
  (def dir (string/join [base ;parts] "/"))
  (var prefix "")
  (each part (string/split "/" dir)
    (set prefix (string prefix part "/"))
    (os/mkdir prefix))
  dir)

# --- The request vocabulary: one declaration each, shared by the CLI, the daemon
# (agent/daemon.janet prompt-request), the TUI and the settings ---

# Rust's thinking levels (ModelThinkingLevel), weakest to strongest. A model request's
# :reasoning is one of them but :off (agent/model.janet request-fields); provider-request
# clamps it to what the model supports (agent/providers.janet clamp-thinking).
(def thinking-ladder [:off :minimal :low :medium :high :xhigh :max])

# The level a string names (case and surrounding space ignored); nil for nil. `what` names
# the value in the error.
(defn checked-thinking-level [value what]
  (unless (nil? value)
    (def level (when (string? value) (keyword (string/ascii-lower (string/trim value)))))
    (assert (index-of level thinking-ladder)
            (string what " must be one of: " (string/join (map string thinking-ladder) ", ")))
    level))

# How far a session's cells reach its working directory (enforced natively).
(def access-levels [:none :read :write :shell])

(defn checked-access-level [value what]
  (def level (when (string? value) (keyword value)))
  (assert (index-of level access-levels)
          (string what " must be " (string/join (map string (slice access-levels 0 -2)) ", ")
                  " or " (string (last access-levels))))
  level)

# Session names become file names: lowercase letters, digits and dashes.
(def session-name-peg (peg/compile '(* (some (+ (range "az" "09") "-")) -1)))
(defn session-name? [x] (and (string? x) (truthy? (peg/match session-name-peg x))))
(defn checked-session-name [name]
  (assert (session-name? name) "session names use lowercase letters, digits and dashes")
  name)

# A turn's model calls when it names none (the daemon's prompt-request default too).
(def default-turn-steps 24)

# --- Command-line options ---

(defn- positive-integer [text flag]
  (def value (scan-number text))
  (assert (and (int? value) (pos? value)) (string flag " must be a positive integer"))
  value)

(defn- yes-no [text flag]
  (case text "yes" true "no" false (error (string flag " must be yes or no"))))

# Every option: [name metavar check doc]. check turns the text given into the option's
# value or raises why not (nil keeps the text). The CLI's usage text, its validation and
# parse-options come from here; each command names its options (`commands` below and in
# agent/cli.janet).
(def option-table
  [[:provider "ID" nil "provider (default: the settings' defaultProvider)"]
   [:model "M" nil "model (default: the settings' defaultModel)"]
   [:session "NAME" (fn [text _] (checked-session-name text)) "durable session name (default \"default\")"]
   [:steps "N" positive-integer (string "model calls per turn (default " default-turn-steps ")")]
   [:context-budget "TOKENS" positive-integer
    "context kept before older results are evicted (default: the settings' compaction, else 100000)"]
   [:thinking (string/join (map string thinking-ladder) "|") checked-thinking-level
    "thinking level (default: the settings' defaultThinkingLevel; off for none)"]
   [:access (string/join (map string access-levels) "|") checked-access-level
    "cells' reach into the working directory (default shell), enforced natively"]
   [:web "yes|no" yes-no "whether cells reach the web (default yes)"]
   [:restore-checkpoints "yes|no" yes-no "allow restoring checkpoints, each confirmed by the user (default no)"]
   [:untrusted "SOURCE" nil "run the turn as outside content from SOURCE (reads only)"]
   [:socket "PATH" nil "daemon socket (default $PRIME_DATA/daemon.sock)"]
   [:question-timeout "SECONDS" positive-integer "how long a cell's question waits for an answer (default 300)"]])

(def- options-by-name (tabseq [row :in option-table] (row 0) row))

# The options of a turn, shared by run, chat, ask and tui.
(def turn-options [:provider :model :session :steps :context-budget :thinking :access :web :restore-checkpoints])

# --name value options (of the command's `names`, each checked) followed by positional
# words; every name in `required` must be given.
(defn parse-options [args names &opt required]
  (def options @{})
  (var i 0)
  (while (and (< i (length args)) (string/has-prefix? "--" (args i)))
    (def name (keyword (string/slice (args i) 2)))
    (assert (index-of name names) (string "unknown option " (args i)))
    (assert (< (+ i 1) (length args)) (string "missing value for " (args i)))
    (def check (get-in options-by-name [name 2]))
    (put options name (if check (check (args (+ i 1)) (args i)) (args (+ i 1))))
    (+= i 2))
  (each name (or required []) (assert (options name) (string "--" name " required")))
  [options (array/slice args i)])

# words joined into lines of at most 96 columns, each after the first indented.
(defn- wrap-words [words indent]
  (def lines @[@""])
  (each word words
    (when (and (> (length (last lines)) indent) (> (+ (length (last lines)) 1 (length word)) 96))
      (array/push lines (buffer (string/repeat " " indent))))
    (def line (last lines))
    (unless (or (empty? line) (string/has-suffix? " " line)) (buffer/push line " "))
    (buffer/push line word))
  lines)

# A command's usage: `prime-odin NAME [--option METAVAR]... OPERANDS`, then what it does.
(defn command-usage [{:name name :options names :required required :operands operands :doc doc}]
  (def words @[(string "  prime-odin " name)])
  (each n (or names [])
    (def flag (string "--" n " " (get-in options-by-name [n 1])))
    (array/push words (if (index-of n (or required [])) flag (string "[" flag "]"))))
  (when operands (array/push words operands))
  (def doc-lines (if doc (wrap-words [(string/repeat " " 6) ;(string/split " " doc)] 6) []))
  (string/join [;(wrap-words words (+ 14 (length name))) ;doc-lines] "\n"))

# The usage text of a command table: each command's line, then what each option means.
(defn commands-usage [commands]
  (def used (distinct (mapcat |(or ($ :options) []) commands)))
  (string "usage:\n" (string/join (map command-usage commands) "\n")
          "\noptions:\n"
          (string/join (seq [[name metavar _ doc] :in option-table :when (index-of name used)]
                         (string "  --" name " " metavar "\n      " doc))
                       "\n")))

# [codepoint byte-length] of the UTF-8 sequence at i, or nil if it is invalid.
(defn utf8-at [s i]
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

# Characters of UTF-8 text, counted and cut the one way every module does: a character
# starts at each byte that is not a continuation byte (Rust's chars() on valid text).
(defn utf8-length [s] (count |(not= 0x80 (band $ 0xC0)) s))

# The first n characters of s.
(defn take-chars [s n]
  (var seen 0)
  (var end (length s))
  (for i 0 (length s)
    (when (not= 0x80 (band (s i) 0xC0))
      (when (= seen n) (set end i) (break))
      (++ seen)))
  (string/slice s 0 end))

# The last n characters of s (all of it when it has at most n).
(defn utf8-tail [s n]
  (var seen 0)
  (var start (length s))
  (var cut 0)
  (loop [i :down-to [(- (length s) 1) 0] :when (not= 0x80 (band (s i) 0xC0))]
    (when (= seen n) (set cut start) (break))
    (++ seen)
    (set start i))
  (string/slice s cut))

# Bidirectional marks (U+200E, U+200F), embeddings, overrides and isolates are shown
# escaped, as the native printable (store.odin) shows them.
(defn- escaped? [cp]
  (or (< cp 32) (<= 0x7f cp 0x9f) (<= 0x200e cp 0x200f) (<= 0x202a cp 0x202e) (<= 0x2066 cp 0x2069)))

# Text safe to write to a terminal: newlines stay, tabs become spaces, other C0/C1
# controls (ESC included), bidirectional controls and invalid UTF-8 are shown escaped.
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
# one line (question.odin parse_line: a choice by number or words, several separated by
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
    (let [parsed (native/ask-parse (json-encode {:items (message :items)}) i line)]
      (if (parsed :error) [:error (parsed :error)] [:answer (parsed :answer) (parsed :note)]))))

# The answer request for an ask from its per-question values and notes.
(defn ask-answer-request [message answers notes]
  {:type "answer" :id (message :id) :answer (first answers) :more (array/slice answers 1) :notes notes})

# --- Lines from stdin ---

# What was read from stdin past the last line taken.
(def- input @"")

# The next line typed on stdin (without its line end), read natively so the event loop
# keeps running meanwhile (a daemon in this process: its children, a question's timeout);
# nil at end of input, :interrupt when Ctrl-C cancelled work in flight (native/terminal-wait),
# :stopped once (stop?) holds (checked whenever the wait ends: native/terminal :restore
# ends it).
(defn read-line [&opt stop?]
  (var line nil)
  (while (nil? line)
    (if-let [at (string/find "\n" input)]
      (do (set line (string/trimr (string/slice input 0 at) "\r"))
        (buffer/blit input input 0 (+ at 1))
        (buffer/popn input (+ at 1)))
      (let [got (native/terminal-read 0)]
        (cond
          (= :timeout got) (let [woke (native/terminal-wait)]
                             (cond (and stop? (stop?)) (set line :stopped)
                                   (= :interrupt woke) (set line :interrupt)))
          (= :resize got) nil
          (nil? got) (do (set line (if (empty? input) :end (string input))) (buffer/clear input))
          (buffer/push input got)))))
  (unless (= :end line) line))

# A question's lines (agent/daemon.janet "question"), answered on stdin, every agent text
# sanitized and shown quoted under a header so it cannot pass for the client's own prompts:
# an ask question by question (one line each in the shared syntax, a line that does not fit
# asked again), a confirmation as one line (only "yes" approves, decided natively; in
# process only on a terminal, else it settles no_user unread). Ends
# when stop? holds. Without a line: at end of input nobody is there (:no-user, where the
# connection can say so: in process; else declined); Ctrl-C cancels the turn with cancel
# (in process), else declines.
(defn- quoted [text] (string/join (map |(string "  | " $) (string/split "\n" text)) "\n"))

(defn- answer-on-stdin [message stop? cancel]
  (def id (message :id))
  (defn send [request] (unless (stop?) ((message :send) request)))
  (defn decline [] (send {:type "answer" :id id :answer nil}))
  # A line, or nil after acting on why there is none.
  (defn line []
    (def got (read-line stop?))
    (if (string? got)
      got
      (do (case got
            :interrupt (if cancel (cancel) (decline))
            :stopped nil
            (if-let [gone (message :no-user)] (gone) (decline)))
        nil)))
  (if (message :items)
    (do
      (eprint "\n[question from the agent]")
      (when (message :context) (eprint (quoted (tui-sanitize (message :context)))))
      (def answers @[])
      (def notes @[])
      (var ended false)
      (eachp [i item] (message :items)
        (unless ended
          (eprin (quoted (ask-item-text message i)) "\nAnswer, " (ask-item-hint item) ": ")
          (var done false)
          (while (not done)
            (def text (line))
            (if (nil? text)
              (do (set ended true) (set done true))
              (match (ask-item-line message i text)
                [:decline] (do (decline) (do (set ended true) (set done true)))
                [:error why] (eprin "(" why ") Answer: ")
                [:answer values note] (do (array/push answers values)
                                        (when note (array/push notes {:item i :choice (first values) :note note}))
                                        (set done true)))))))
      (unless ended (send (ask-answer-request message answers notes))))
    (if (and cancel (= "confirm" (message :kind)) (not (native/terminal :confirm)))
      # In process (run, chat), a confirmation is answered only on a terminal (natively
      # too, store.odin answers_on_stdin): piped stdin is not read for it, so a chat's
      # queued prompt lines stay prompts.
      (do (eprint "\n" (tui-sanitize (message :text)) "\n[not a terminal: nobody to approve]")
        (send {:type "answer" :id id :answer "no_user"}))
      (do
        (eprin "\n" (tui-sanitize (message :text))
               (if (= "confirm" (message :kind)) "\nType yes to approve: " "\nAnswer: "))
        (when-let [text (line)] (send {:type "answer" :id id :answer text}))))))

# Shows a turn's protocol messages (agent/daemon.janet event-message) on the terminal, for
# the line clients (ask, run, chat): the answer on stdout, tool activity, questions and the
# summary on stderr. A question is answered on stdin by a fiber of its own, so the turn's
# messages (its question-closed on a timeout or cancel) keep arriving meanwhile; keys typed
# ahead of it are discarded. cancel, given in process (run, chat), is how Ctrl-C during a
# question cancels the turn (elsewhere Ctrl-C ends the client).
# What a client shows of a compaction message (agent/daemon.janet event-message).
(defn compaction-line [message]
  (case (message :status)
    "start" (string "[compacting the context" (if (message :tokens-before) (string ", " (message :tokens-before) " tokens") "") "]")
    "done" "[context compacted]"
    "skipped" (when (message :error) (string "[compaction skipped: " (tui-sanitize (string (message :error))) "]"))
    "failed" (string "[compaction failed: " (tui-sanitize (string (message :error))) "]")
    nil))

(defn line-display [&named cancel]
  (var open nil) # the id of the question being answered
  (fn show [message]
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
      "compaction" (when-let [line (compaction-line message)] (eprint "\n" line))
      "notify" (eprint "\n[" (tui-sanitize (string (message :level))) "] " (tui-sanitize (string (message :message))))
      "question" (let [id (message :id)]
                   (set open id)
                   # On a terminal, nothing typed before the question answers it.
                   (when (native/terminal :line) (buffer/clear input))
                   (ev/go (fn [] (answer-on-stdin message |(not= id open) cancel))))
      "question-closed" (do
                          (when (= open (message :id))
                            (set open nil)
                            # Ends the reader's wait (it sees the question closed).
                            (native/terminal :restore))
                          (unless (= "answered" (message :status)) (eprint "\n[question " (message :status) "]")))
      "answer-refused" (eprint "answer refused: " (tui-sanitize (string (message :error))))
      nil)))

# The fields of a daemon prompt request (agent/daemon.janet prompt-request) from a turn's
# options. The provider, model and budgets are sent only when given, so the daemon's
# settings and defaults apply otherwise.
(defn prompt-fields [turn]
  {:cwd (os/cwd) :provider (when (turn :provider) (string (turn :provider))) :model (turn :model)
   :access (string (turn :access)) :web (turn :web)
   :steps (turn :steps)
   :context-budget (turn :context-budget)
   :restore-checkpoints (turn :restore-checkpoints)
   # --thinking: the session's level from this turn on ("off" for none).
   :reasoning (when (turn :reasoning) (string (turn :reasoning)))})

# A turn from its (parsed) options; :steps is nil when not given. --provider, --model and --thinking win over the
# settings (agent/settings.janet session-choice resolves them where the session opens);
# --context-budget over them too.
(defn turn-config [options]
  {:provider (when-let [p (options :provider)] (keyword p))
   :model (options :model)
   :session (or (options :session) "default")
   :access (or (options :access) :shell)
   :web (not= false (options :web))
   :restore-checkpoints (= true (options :restore-checkpoints))
   :steps (options :steps)
   :context-budget (options :context-budget)
   :reasoning (options :thinking)})

(defn- socket-path [options] (or (options :socket) (string (data-dir) "/daemon.sock")))

# Sends one request and calls on-message for each reply until the last one: done or error
# for a prompt, the first reply otherwise. A question carries :send, which sends a request
# (an answer) on this connection.
(defn daemon-request [path request on-message]
  (def conn (net/connect :unix path))
  (defn send-request [r] (:write conn (string (json-encode r) "\n")))
  (def final (when (index-of (request :type) ["prompt" "compact"]) ["done" "error"]))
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

(defn- ask-command [options words]
  (assert (not (empty? words)) "prompt required")
  (def turn (turn-config options))
  (def last (daemon-request (socket-path options)
                            (merge (prompt-fields turn)
                                   {:type "prompt" :session (turn :session) :text (string/join words " ")
                                    :untrusted (options :untrusted)})
                            (line-display)))
  (if (and (= "done" (last :type)) (= "complete" (last :status))) 0 1))

(defn- sessions-command [options _]
  (def reply (daemon-request (socket-path options) {:type "sessions"} (line-display)))
  (each s (or (reply :sessions) []) (print (tui-sanitize (string/format "%s  %s  %s" (s :name) (s :model) (s :cwd)))))
  (if (= "sessions" (reply :type)) 0 1))

# The daemon client's commands (the host routes them here, loading only this file and
# agent/json.janet: main.odin CLIENT_COMMANDS); agent/cli.janet's table includes them.
# :run takes the parsed options and the positional words.
(def client-commands
  [{:name "ask" :run ask-command :options [:socket ;turn-options :untrusted] :operands "PROMPT..."
    :doc (string "one turn on a session of a running serve; its questions are answered on stdin. --steps and"
                 " --context-budget apply to this turn, the other options when the prompt creates the session")}
   {:name "sessions" :run sessions-command :options [:socket] :doc "the daemon's open sessions"}])

# Runs a command of a table: its options parsed and checked, then its :run.
(defn dispatch-command [commands args]
  (def command (find |(= (first args) ($ :name)) commands))
  (def [options words] (parse-options (array/slice args 1) (or (command :options) []) (command :required)))
  ((command :run) options words))

(defn client-main [args]
  (try
    (if (find |(= (first args) ($ :name)) client-commands)
      (dispatch-command client-commands args)
      (error (string "not a client command: " (first args))))
    ([err] (eprint "error: " err) 1)))
