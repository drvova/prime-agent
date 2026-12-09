# The terminal UI: a daemon client that renders a session's stream.
#
# The pieces that decide what to show are pure (key decoding, the line
# editor, event rendering) and tested as such; `run` wires them to the
# terminal and the daemon. First paint never waits on the network: the frame
# is drawn before the daemon connection is made, on its own fiber.

(import ./std/json :as json)
(import ./telemetry :as tm)

(def esc "\e[")
(defn- sgr [code text] (string esc code "m" text esc "0m"))

# ------------------------------------------------------------------
# Keys

(defn decode-keys
  ```Split raw terminal input into keys: a character string, or one of
  :enter :backspace :left :right :up :down :home :end :delete :ctrl-c
  :ctrl-d :ctrl-u :ctrl-a :ctrl-e :ctrl-w :tab :escape.```
  [bytes]
  (def out @[])
  (var i 0)
  (def n (length bytes))
  (while (< i n)
    (def b (bytes i))
    (cond
      (and (= b 27) (< (inc i) n) (= (bytes (inc i)) 91) (< (+ i 2) n))
      (let [c (bytes (+ i 2))]
        (array/push out (case c 65 :up 66 :down 67 :right 68 :left 72 :home 70 :end
                          51 (do (++ i) :delete) :escape))
        (+= i 3))
      (= b 27) (do (array/push out :escape) (++ i))
      (or (= b 13) (= b 10)) (do (array/push out :enter) (++ i))
      (or (= b 127) (= b 8)) (do (array/push out :backspace) (++ i))
      (= b 3) (do (array/push out :ctrl-c) (++ i))
      (= b 4) (do (array/push out :ctrl-d) (++ i))
      (= b 21) (do (array/push out :ctrl-u) (++ i))
      (= b 1) (do (array/push out :ctrl-a) (++ i))
      (= b 5) (do (array/push out :ctrl-e) (++ i))
      (= b 23) (do (array/push out :ctrl-w) (++ i))
      (= b 9) (do (array/push out :tab) (++ i))
      (< b 32) (++ i)
      # A UTF-8 sequence stays one character.
      (let [len (cond (< b 0x80) 1 (< b 0xE0) 2 (< b 0xF0) 3 4)]
        (array/push out (string/slice bytes i (min n (+ i len))))
        (+= i len))))
  out)

# ------------------------------------------------------------------
# Line editor (cursor counted in characters)

(defn editor "An empty editor." [] {:chars [] :cursor 0 :history [] :hpos nil})

(defn editor-text "The editor's line." [ed] (string/join (ed :chars)))

(defn edit
  ```Apply a key. Returns [editor action] where action is nil, [:submit text],
  :interrupt (ctrl-c) or :quit (ctrl-d on an empty line).```
  [ed key]
  (def cs (ed :chars))
  (def c (ed :cursor))
  (defn edited [chars cursor] (merge ed {:chars chars :cursor cursor}))
  (if (string? key)
    [(edited [;(slice cs 0 c) key ;(slice cs c)] (inc c)) nil]
    (case key
      :enter [(merge ed {:chars [] :cursor 0 :hpos nil
                         :history (if (empty? cs) (ed :history) [;(ed :history) (editor-text ed)])})
              [:submit (editor-text ed)]]
      :backspace [(if (pos? c) (edited [;(slice cs 0 (dec c)) ;(slice cs c)] (dec c)) ed) nil]
      :delete [(if (< c (length cs)) (edited [;(slice cs 0 c) ;(slice cs (inc c))] c) ed) nil]
      :left [(edited cs (max 0 (dec c))) nil]
      :right [(edited cs (min (length cs) (inc c))) nil]
      :home [(edited cs 0) nil]
      :ctrl-a [(edited cs 0) nil]
      :end [(edited cs (length cs)) nil]
      :ctrl-e [(edited cs (length cs)) nil]
      :ctrl-u [(edited (slice cs c) 0) nil]
      :ctrl-w (let [start (do (var j c)
                            (while (and (pos? j) (= (cs (dec j)) " ")) (-- j))
                            (while (and (pos? j) (not= (cs (dec j)) " ")) (-- j))
                            j)]
                [(edited [;(slice cs 0 start) ;(slice cs c)] start) nil])
      :up (let [h (ed :history)
                pos (max 0 (dec (or (ed :hpos) (length h))))]
            (if (empty? h) [ed nil]
              (let [chars (tuple/slice (decode-keys (h pos)))]
                [(merge ed {:chars chars :cursor (length chars) :hpos pos}) nil])))
      :down [(merge ed {:chars [] :cursor 0 :hpos nil}) nil]
      :ctrl-c [ed :interrupt]
      :ctrl-d [ed (if (empty? cs) :quit nil)]
      [ed nil])))

(defn render-input
  "The prompt line: clear it, draw the text, place the cursor."
  [ed]
  (string "\r" esc "2K" (sgr "1;36" "> ") (editor-text ed)
          "\r" esc (+ 2 (ed :cursor)) "C"))

# ------------------------------------------------------------------
# Stream events

(defn- indent [text] (string/replace-all "\n" "\n  " text))

(defn render-event
  "The text a stream event adds to the transcript area."
  [d]
  (case (d :type)
    "text" (d :delta)
    "call" (string "\n" (sgr "2;33" (string "▸ eval\n  " (indent (d :code)))) "\n")
    "result" (let [body (string (or (d :output) "") (or (d :value) (d :error) ""))
                   ok (= (d :status) "ok")]
               (string (sgr (if ok "2;32" "2;31") (string "  " (indent (string/trimr body)))) "\n"))
    "turn_end" (string "\n" (sgr "2" (string "— " (d :stop))) "\n")
    "retry" (string (sgr "33" (string/format "  retrying (attempt %d in %.1fs): %s" (d :attempt) (d :delay) (d :error))) "\n")
    "notify" (string (sgr "1;35" (string "◆ " (d :text))) "\n")
    "compaction" (if (= (d :phase) "end") (string (sgr "2" (string "  (compacted " (d :replaced) " earlier messages)")) "\n") "")
    "session_crashed" (string (sgr "1;31" (string "✖ the session's kernel crashed: " (d :error))) "\n")
    "session_recovered" (string (sgr "32" "  the session was rebuilt with a fresh kernel; its definitions are gone") "\n")
    "session_failed" (string (sgr "1;31" "✖ the session kept crashing and was closed") "\n")
    ""))

(defn header
  "The first frame: what is running and how to leave."
  [info]
  (string esc "2J" esc "H" (sgr "1" "Prime Agent") "  " (sgr "2" (string (info :cwd) " · " (info :model)))
          "\n" (sgr "2" "Enter sends · /help lists commands · Ctrl-C aborts a turn · Ctrl-D quits") "\n\n"))

# ------------------------------------------------------------------
# Slash commands

(def commands
  "Slash commands: name -> [usage, doc]."
  {"help" ["/help" "list the commands"]
   "quit" ["/quit" "leave (the session keeps running in the daemon)"]
   "model" ["/model <id>" "switch this session's model"]
   "fork" ["/fork" "continue in a copy of this session"]
   "agents" ["/agents" "this session's sub-agents"]
   "usage" ["/usage" "tokens used and their cost"]
   "compact" ["/compact [focus]" "summarize the older conversation now"]
   "checkpoints" ["/checkpoints" "workspace checkpoints, newest first"]
   "restore" ["/restore <id>" "put the workspace back as a checkpoint recorded it"]
   "abort" ["/abort" "stop the running turn"]})

(defn command
  ```Read a line as a slash command: nil when it is not one, else
  {:local :quit|:help :name n}, {:method m :params p :name n} or {:error text}.```
  [text]
  (when (string/has-prefix? "/" text)
    (def [name & args] (filter |(not= $ "") (string/split " " (string/slice text 1))))
    (def rest (string/join args " "))
    (defn need [what] (if (empty? args) {:error (string "/" name " needs " what)} nil))
    (case name
      "help" {:local :help :name name}
      "quit" {:local :quit :name name}
      "model" (or (need "a model id") {:method "session.set_model" :params {:model (first args)} :name name})
      "fork" {:method "session.fork" :params {} :name name}
      "agents" {:method "session.children" :params {} :name name}
      "usage" {:method "session.usage" :params {} :name name}
      "compact" {:method "session.compact" :params (if (empty? args) {} {:focus rest}) :name name}
      "checkpoints" {:method "session.checkpoints" :params {} :name name}
      "restore" (or (need "a checkpoint id") {:method "session.restore" :params {:checkpoint (first args)} :name name})
      "abort" {:method "session.abort" :params {} :name name}
      {:error (string "unknown command /" name "; /help lists them")})))

(defn help-text "The /help text." []
  (string/join (map |(string/format "  %-18s %s" ((commands $) 0) ((commands $) 1)) (sort (keys commands))) "\n"))

(defn render-result
  "The text a command's result shows."
  [name r]
  (case name
    "model" (string "model: " r)
    "fork" (string "now in " (r :id))
    "agents" (if (empty? r) "no sub-agents"
               (string/join (map |(string/format "  %s  %s  %s" ($ :id) ($ :status) (or ($ :name) "")) r) "\n"))
    "usage" (string/format "%d in, %d out on %s ($%.4f)" (get r :input 0) (get r :output 0) (r :model) (get r :cost 0))
    "compact" (string "compacted " (get r :replaced 0) " messages")
    "checkpoints" (if (empty? r) "no checkpoints"
                    (string/join (map |(string/format "  %s  %s" (string/slice ($ :id) 0 12) ($ :label)) r) "\n"))
    "restore" (string/format "restored %d files, removed %d; /restore %s undoes it"
                             (r :restored) (length (r :removed)) (string/slice (r :undo) 0 12))
    "abort" "aborted"
    (string/format "%q" r)))

# ------------------------------------------------------------------
# The terminal loop

(defn run
  ```Run the TUI. `connect` returns a daemon client (called on a background
  fiber after first paint); `info` is {:cwd :model :session :env :script
  :telemetry}, :telemetry the launch's telemetry client (never waited on
  while the TUI starts or runs; given a bounded last delivery at exit).```
  [connect info &named tty-lib]
  (def started (os/clock :monotonic))
  (def telemetry (info :telemetry))
  (defn track [name props] (when telemetry (tm/track telemetry name props)))
  (defn ms-since [t] (math/round (* 1000 (- (os/clock :monotonic) t))))
  (def tty-fd 0)
  (def out stdout)
  (defn paint [s] (file/write out s) (file/flush out))
  (paint (header info))
  (def raw? (and tty-lib ((tty-lib "isatty") tty-fd)))
  (when raw? ((tty-lib "raw") tty-fd))
  (var ed (editor))
  (var running false)
  (def client-ch (ev/chan 1))
  (ev/go (fn []
           (def c (try (connect) ([err] (paint (string "\r\n" (sgr "31" (string "error: " err)) "\r\n")) nil)))
           (unless c (ev/give client-ch nil))
           (when c
             (def call (c :call))
             (def attach-started (os/clock :monotonic))
             (def sid (if (info :session)
                        ((call "session.open" {:id (info :session) :env (info :env)}) :id)
                        ((call "session.create" {:cwd (info :cwd) :model (info :model) :env (info :env)
                                                 :script (info :script)}) :id)))
             (call "subscribe" {:topic (string "agent/" sid "/stream")})
             # The launch's startup events, handed to the worker: nothing here waits on delivery.
             (def kind (if (info :session) "resumed" "cold"))
             (track "agent startup stage" {:stage "session_attach" :outcome "completed" :startup_kind kind
                                           :duration_ms (ms-since attach-started) :timing_scope "system_work"})
             (track "startup" {:duration_ms (ms-since started) :phase_timings {:daemon_ready (ms-since started)}
                               :execution_mode "interactive"})
             (track "agent startup stage" {:stage "ui_ready" :outcome "completed" :startup_kind kind
                                           :duration_ms (ms-since started) :timing_scope "system_work"})
             (when telemetry (tm/flush-now telemetry))
             (ev/give client-ch [c sid])
             (forever
               (def ev (ev/take (c :events)))
               (unless ev (break))
               # The subscription's backfilled marker carries no event, and
               # the queue view's updates draw nothing here.
               (def d (ev :data))
               (unless (or (nil? d) (= (d :type) "queue_update"))
                 (when (= (d :type) "turn_end") (set running false))
                 # While a turn streams, output continues where it is; at the
                 # prompt, the prompt line is cleared first and drawn again after.
                 (def text (string/replace-all "\n" "\r\n" (render-event d)))
                 (paint (if (and (not running) (not= (d :type) "turn_end")) (string "\r" esc "2K" text) text))
                 (unless running (paint (render-input ed)))))))
         nil (ev/chan 1))
  (def conn (ev/take client-ch))
  (unless conn
    (when raw? ((tty-lib "restore") tty-fd))
    (when telemetry (tm/shutdown telemetry 1))
    (break 1))
  (def client (conn 0))
  (var sid (conn 1))
  (paint (render-input ed))
  (def input (os/open "/dev/stdin" :r))
  (var quit false)
  (var exit-reason "daemon_closed")
  (defer (when raw? ((tty-lib "restore") tty-fd))
    (while (not quit)
      (def bytes (ev/read input 1024))
      (unless bytes (break))
      (each key (decode-keys bytes)
        (def [ed2 action] (edit ed key))
        (set ed ed2)
        (match action
          [:submit text]
          (unless (empty? (string/trim text))
            (paint "\r\n")
            (def c (command text))
            (when (and c (not (c :error))) (track "agent command used" {:command_name (c :name)}))
            (defn show [t] (paint (string (string/replace-all "\n" "\r\n" t) "\r\n")))
            (cond
              (nil? c) (do (set running true) ((client :call) "session.prompt" {:id sid :text text}))
              (c :error) (show (sgr "31" (c :error)))
              (= (c :local) :quit) (do (set exit-reason "session_request") (set quit true))
              (= (c :local) :help) (show (help-text))
              (let [[ok r] (protect ((client :call) (c :method) (merge (c :params) {:id sid})))]
                (if ok
                  (do
                    (when (= (c :name) "fork")
                      (set sid (r :id))
                      ((client :call) "subscribe" {:topic (string "agent/" sid "/stream")}))
                    (when (= (c :name) "abort") ((client :call) "session.resume" {:id sid}) (set running false))
                    (show (render-result (c :name) r)))
                  (show (sgr "31" (string "error: " r)))))))
          :interrupt (if running
                       (do ((client :call) "session.abort" {:id sid})
                         ((client :call) "session.resume" {:id sid})
                         (set running false))
                       (do (set exit-reason "ctrl_c_twice") (set quit true)))
          :quit (do (set exit-reason "ctrl_d") (set quit true))
          nil)
        (unless running (paint (render-input ed)))))
    (paint "\r\n")
    ((client :close))
    (track "tui exit" {:exit_reason exit-reason :turn_active running})
    # The screen is already left: the last delivery is bounded, never a hang.
    (when telemetry (tm/shutdown telemetry 1)))
  0)
