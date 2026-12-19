# A debug adapter for tests: (omp agent/json.janet tests/fixtures/dap-adapter.janet).
# It debugs "toy" programs, one statement per line: `set NAME VALUE`, `print TEXT`, `spin`
# (runs until paused; a step passes it) and `exit CODE`; running off the end exits 0. As debugpy does, it
# sends `initialized` only once `launch` arrives and answers `launch` after
# configurationDone. Breakpoints stop before their line runs; stopOnEntry stops at line 1.
# A launch with the argument --ask-terminal first asks the client runInTerminal and
# remembers the answer (evaluate `__terminal`). `evaluate` reads variables.

(var counter 0)
(defn send [message]
  (def body (json-encode (merge message {:seq (++ counter)})))
  (prin "Content-Length: " (length body) "\r\n\r\n" body)
  (flush))
(defn event [name &opt body] (send (if body {:type "event" :event name :body body} {:type "event" :event name})))
(defn respond [request &opt body]
  (send (merge {:type "response" :request_seq (request :seq) :command (request :command) :success true}
               (if body {:body body} {}))))
(defn refuse [request message]
  (send {:type "response" :request_seq (request :seq) :command (request :command) :success false :message message}))

(defn read-message []
  (var size nil)
  (var done false)
  (while (not done)
    (def line (file/read stdin :line))
    (when (nil? line) (os/exit 0))
    (def text (string/trimr (string line) "\r\n"))
    (if (empty? text)
      (set done true)
      (when-let [m (peg/match '(* "Content-Length:" (any " ") (<- :d+)) text)] (set size (scan-number (m 0))))))
  (json-decode (file/read stdin size)))

(def state @{:program nil :lines @[] :at 1 :vars @{} :breakpoints @{} :launch nil :stop-on-entry false
             :running false :terminal nil})

(defn stop [reason]
  (put state :running false)
  (event "stopped" {:reason reason :threadId 1 :allThreadsStopped true}))

(defn finish [code]
  (put state :running false)
  (event "exited" {:exitCode code})
  (event "terminated"))

# Runs from the current line until a breakpoint, a spin, an exit or the end; with step,
# runs one line and stops.
(defn run [&opt step]
  (put state :running true)
  (var first-line true)
  (var outcome nil)
  (while (nil? outcome)
    (def at (state :at))
    (def line (get (state :lines) (- at 1)))
    (cond
      (nil? line) (set outcome [:exit 0])
      (and (not first-line) ((state :breakpoints) at)) (set outcome [:stop "breakpoint"])
      (and (not first-line) step) (set outcome [:stop "step"])
      (let [[word arg rest] (string/split " " line 0 3)]
        (case word
          "set" (put (state :vars) arg rest)
          "print" (event "output" {:category "stdout" :output (string (string/slice line 6) "\n")})
          "exit" (set outcome [:exit (scan-number arg)])
          "spin" (unless step (set outcome [:spin])))
        (unless (and (= word "spin") (not step)) (put state :at (+ at 1)))))
    (set first-line false))
  (case (outcome 0)
    :exit (finish (outcome 1))
    :stop (stop (outcome 1))
    :spin nil))

(defn frame []
  {:id 1 :name "main" :source {:path (state :program) :name "prog"} :line (state :at) :column 1})

(forever
  (def m (read-message))
  (def args (or (m :arguments) {}))
  (case (m :type)
    "response" (when (= "runInTerminal" (m :command))
                 (put state :terminal (if (m :success) "ok" (m :message))))
    "request"
    (case (m :command)
      "initialize" (respond m {:supportsConfigurationDoneRequest true :supportsTerminateRequest true
                               :supportsLoadedSourcesRequest true})
      "launch"
      (if-let [text (try (slurp (args :program)) ([_] nil))]
        (do
          (put state :program (args :program))
          (put state :lines (string/split "\n" (string/trimr text)))
          (put state :stop-on-entry (args :stopOnEntry))
          (put state :launch m)
          (when (index-of "--ask-terminal" (or (args :args) []))
            (send {:type "request" :command "runInTerminal" :arguments {:kind "integrated" :cwd "/" :args ["true"]}}))
          (event "initialized"))
        (refuse m (string "program not found: " (args :program))))
      "attach" (refuse m "attach is not supported by the toy adapter")
      "configurationDone"
      (do (respond m)
        (when-let [launch (state :launch)]
          (respond launch)
          (event "process" {:name (state :program)})
          (if (state :stop-on-entry) (stop "entry") (run))))
      "setBreakpoints"
      (let [lines (map |($ :line) (or (args :breakpoints) []))]
        (put state :breakpoints (tabseq [l :in lines] l true))
        (respond m {:breakpoints (map |(if (<= $ (length (state :lines)))
                                         {:id $ :verified true :line $}
                                         {:verified false :message "line out of range"})
                                      lines)}))
      "setFunctionBreakpoints"
      (respond m {:breakpoints (map (fn [_] {:verified false :message "no functions in toy"}) (or (args :breakpoints) []))})
      "threads" (respond m {:threads [{:id 1 :name "main"}]})
      "stackTrace" (respond m {:stackFrames [(frame)] :totalFrames 1})
      "scopes" (respond m {:scopes [{:name "Locals" :variablesReference 1000 :expensive false}]})
      "variables"
      (respond m {:variables (seq [k :in (sort (keys (state :vars)))]
                               {:name k :value ((state :vars) k) :type "str" :variablesReference 0})})
      "evaluate"
      (let [e (args :expression)]
        (cond
          (= e "__terminal") (respond m {:result (string (state :terminal)) :variablesReference 0})
          ((state :vars) e) (respond m {:result ((state :vars) e) :type "str" :variablesReference 0})
          (refuse m (string "cannot evaluate " e))))
      "continue" (do (respond m {:allThreadsContinued true}) (run))
      "next" (do (respond m) (run true))
      "stepIn" (do (respond m) (run true))
      "stepOut" (do (respond m) (run))
      "pause" (do (respond m) (when (state :running) (stop "pause")))
      "loadedSources" (respond m {:sources [{:path (state :program) :name "prog"}]})
      "terminate" (do (respond m) (event "terminated"))
      "disconnect" (do (respond m) (os/exit 0))
      (refuse m (string "unknown request " (m :command))))))
