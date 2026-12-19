# The daemon protocol, declared once. agent/daemon.janet serves it on a Unix socket that
# only the user can reach (one JSON object per line) and in process (daemon-local, the
# TUI and the launch); agent/client.janet and agent/tui.janet are its clients. Every
# request kind and every message the daemon sends is a contract here (agent/contracts.janet
# fields), from which the rest derives: the daemon decodes each request by its kind (a
# malformed one is answered {"type":"error","error":...} with the contract's message) and
# dispatches the decoded request to the kind's handler (daemon.janet daemon-handlers);
# every message it sends is checked against its kind; a client reads a request's replies
# until one of the kind's :replies (or an error); README.md's "Daemon protocol" section is
# (protocol-doc) (tests/protocol.janet checks all of this).
#
# A check either answers whether a value fits or raises its own message.

(defn session-name? "Whether v is a daemon session name." [v]
  (and (string? v) (truthy? (peg/match '(* (some (+ (range "az" "09") "-")) -1) v))))

(defn- must [ok? message] (fn [v] (if (ok? v) true (error message))))
(defn- one-of [& values] (fn [v] (truthy? (index-of v values))))
(defn- anything [_] true)
(defn- positive-integer [name] (must |(and (int? $) (pos? $)) (string name " must be a positive integer")))

(def session-field
  [:session (must session-name? "session names use lowercase letters, digits and dashes") true
   "the daemon session: lowercase letters, digits and dashes; an OMP session's id continues it"])
(def access-field
  [:access (must (one-of "none" "read" "write" "shell") "access must be none, read, write or shell") false
   "none, read, write or shell (default)"])

# A prompt's turn limits when the request gives none.
(def prompt-defaults {:steps 24 :context-budget 100000})

(def daemon-requests
  "Every request kind: :doc, :fields, the reply that ends it (:replies) and the messages
  that may come before (:events)."
  {"prompt"
   {:doc ``Runs a turn of the session, opening it on first use (cwd, provider, model, access,
     web, restore-checkpoints, thinking and pin-model apply then). A text naming a registered
     command (/help, /model, ...: the core cell's and the cells' commands) runs it instead:
     its report comes as text, then a command message when it asks the client for something.
     Questions are asked on this connection, which answers them. A state message precedes
     done.``
    :events ["text" "thinking" "tool" "tool-result" "question" "question-closed" "command" "state"]
    :replies ["done"]
    :fields [session-field
             [:text :string true "the prompt or command line"]
             [:cwd :string false "the session's working directory, an existing directory"]
             [:provider :string false "required when the prompt opens the session"]
             [:model :string false "required when the prompt opens the session"]
             access-field
             [:web :boolean false "web tools (default true)"]
             [:restore-checkpoints :boolean false "allow restoring checkpoints"]
             [:thinking :string false "a thinking level"]
             [:pin-model :boolean false "the given model wins over the one a reopened OMP session recorded"]
             [:interactive :boolean false "commands ask for pickers (command actions) instead of listing text"]
             [:untrusted (must |(and (string? $) (<= 1 (length $) 200)) "untrusted names the outside source, 1 to 200 characters")
              false "the outside source of the text (e.g. a relayed webhook), 1 to 200 characters: the turn runs untrusted; a client can only lower trust"]
             [:steps (positive-integer "steps") false (string "a positive integer, this turn's step limit (default " (prompt-defaults :steps) ")")]
             [:context-budget (positive-integer "context-budget") false
              (string "a positive integer, this turn's context budget in tokens (default " (prompt-defaults :context-budget) ")")]]}
   "answer"
   {:doc ``Answers an open question, only on the connection of the prompt that asked. A
     confirmation's answer is a string (only "yes" approves). An ask's is the first question's
     value(s), more the others' in order; it is checked against the question
     (agent/question.janet) and one that does not fit is refused, the question staying open.``
    :replies ["answered" "answer-refused"]
    :fields [[:id :string true "the question's id"]
             [:answer anything false "a string or a list of strings; absent or null declines"]
             [:more :array false "the other questions' values, in order"]
             [:notes :array false "[{item, choice, note}]"]]}
   "cancel"
   {:doc "Cancels the session's running turn: its model streams, eval sessions, subagents and open question."
    :replies ["cancel"]
    :fields [session-field]}
   "history"
   {:doc "A bounded, sanitized summary of the session's transcript (open, or its OMP session file under cwd)."
    :replies ["history"]
    :fields [session-field [:cwd :string false "where to find the session's file (default the daemon's directory)"]]}
   "sessions"
   {:doc "The open sessions." :replies ["sessions"] :fields []}
   "commands"
   {:doc "The command registry and the file commands, templates and skills a client completes."
    :replies ["commands"]
    :fields [[:session session-name? false "the open session whose inputs to list"]
             [:cwd :string false "where to discover inputs when the session is not open"]]}
   "state"
   {:doc "The open session's state (only the session when it is not open)."
    :replies ["state"]
    :fields [session-field]}
   "close"
   {:doc "Closes the session after its running turn." :replies ["closed"] :fields [session-field]}})

(def daemon-messages
  "Every message the daemon sends: :doc and :fields."
  {"text" {:doc "Model or command text, as it arrives." :fields [[:delta :string true]]}
   "thinking" {:doc "Model thinking, as it arrives." :fields [[:delta :string true]]}
   "tool" {:doc "A tool call starts." :fields [[:name :string true]]}
   "tool-result" {:doc "A tool call's result." :fields [[:name :string false] [:text :string true] [:error :boolean true]]}
   "question"
   {:doc ``A question to the human. A confirmation (native: checkpoint restore) has its summary
     as text; an ask has its questions as items (agent/question.janet), text and choices
     repeating the first one's. Unanswered it settles timed_out within the question timeout.``
    :fields [[:id :string true "unguessable; only this connection answers it"]
             [:kind (one-of "confirm" "ask") true "confirm or ask"]
             [:text :string true]
             [:choices :array false "the choices' values, for a one-question ask"]
             [:items :array false ``[{key?, text, kind: text|single|multi|yes_no|deck,
               choices?: [{value, label?, description?}], cards?, default?}]``]
             [:context :string false]]}
   "question-closed"
   {:doc "A question settled."
    :fields [[:id :string true] [:status (one-of "answered" "timed_out" "no_user" "cancelled") true
                                 "answered, timed_out, no_user (the client went) or cancelled"]]}
   "command"
   {:doc "A command asks the client for something (a picker, the input line, a switch, exit)."
    :fields [[:name :string true] [:actions :array true]]}
   "state"
   {:doc "The session's state for status lines (session-state)."
    :fields [[:session :string true] [:provider :string false] [:model :string false]
             [:thinking :string false] [:levels :array false "the model's thinking levels"]
             [:context-tokens :number false] [:context-window :number false]
             [:cost :number false] [:session-id :string false] [:title :string false]]}
   "done" {:doc "The prompt ended." :fields [[:status :string true] [:usage :object true] [:error :string false]]}
   "answered" {:doc "The answer was taken." :fields [[:id :string true]]}
   "answer-refused" {:doc "The answer was refused." :fields [[:id :string true] [:error :string true]]}
   "cancel" {:doc "Whether a turn was running." :fields [[:session :string true] [:cancelled :boolean true]]}
   "history"
   {:doc "The session's transcript summary."
    :fields [[:session :string true] [:total :integer true]
             [:entries :array true "[{kind: user|text|tool, text, name?, error?}]"]]}
   "sessions" {:doc "The open sessions." :fields [[:sessions :array true "[{name, cwd, model}]"]]}
   "commands"
   {:doc "Completions."
    :fields [[:commands :array true "[{name, aliases, args, description, subcommands?, cell?}]"]
             [:inputs :array true "[{name, description, kind: command|template|skill}]"]]}
   "closed" {:doc "The session is closed." :fields []}
   "error" {:doc "A request failed (a malformed one: the contract's message)." :fields [[:error :string true]]}})

(defn protocol-decode
  "message checked against its kind in kinds (daemon-requests or daemon-messages): a fresh
  table of its declared fields, or the declared error."
  [kinds message]
  (assert (dictionary? message) "expected object")
  (def kind (message :type))
  (def declared (or (get kinds kind) (error (string "unknown " (if (= kinds daemon-requests) "request" "message") " type " kind))))
  (contract-decode [[:type string? true] ;(declared :fields)] message))

(defn- doc-text [text] (string/join (map string/trim (string/split "\n" text)) " "))

(defn- doc-fields [fields]
  (seq [[name check required doc] :in fields]
    (string "  - `" name "`" (if (keyword? check) (string " " check) "") (if required "" " (optional)")
            (if doc (string ": " (doc-text doc)) ""))))

(defn protocol-doc "The protocol's reference (README.md \"Daemon protocol\")." []
  (def out @["Requests (client to daemon); each ends with one of its replies, or `error`:" ""])
  (each kind (sorted (keys daemon-requests))
    (def r (daemon-requests kind))
    (array/push out (string "- `" kind "` -> " (string/join (map |(string "`" $ "`") (r :replies)) " | ")
                            (if (r :events) (string " (before it: " (string/join (r :events) ", ") ")") "")
                            ". " (doc-text (r :doc))))
    (array/concat out (doc-fields (r :fields))))
  (array/push out "" "Messages (daemon to client):" "")
  (each kind (sorted (keys daemon-messages))
    (def m (daemon-messages kind))
    (array/push out (string "- `" kind "`. " (doc-text (m :doc))))
    (array/concat out (doc-fields (m :fields))))
  (string/join out "\n"))
