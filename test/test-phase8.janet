(use ./harness)
(import ../src/agent :as agent)
(import ../src/session :as session)
(import ../src/log :as log)
(import ../src/types :as types)
(import ../src/tui/commands :as commands)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/bus :as bus)
(import ../src/runtime/rpc :as rpc)
(import ../src/kernel/worker :as worker)
(import ../src/std/http :as http)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-p8-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(defn fresh-dir [name] (def d (string tmp "/" name)) (os/mkdir d) d)

# ------------------------------------------------------------------
# Crashes

(deftest a-crashed-kernel-fails-its-turn-and-the-session-is-rebuilt
  (def dir (fresh-dir "crash"))
  (def rt (runtime/make-runtime dir))
  (put rt :crash-backoff 0.01)
  (def sub (bus/subscribe (rt :bus) "agent/c1/*" 64))
  (def e (runtime/open-session rt "c1" {:create true :cwd tmp :model "faux" :kernel-extra {:test-seams true}
                                        # The session's one script runs on across its rebuild.
                                        :script @[{:code "(def x 1) x"} {:text "first"}
                                                  {:code "(agent-receive :timeout 30)"}
                                                  {:code "x"} {:text "after"}]}))
  (defer (runtime/shutdown rt)
    (def t1 (runtime/prompt rt "c1" "one"))
    (is= "done" ((runtime/wait-task rt (t1 :id) 10) :status))
    # The kernel dies while the next turn waits on a cell.
    (def k (get-in e [:session :kernel]))
    (def t2 (runtime/prompt rt "c1" "two"))
    (ev/with-deadline 10
      (while (not= "(agent-receive :timeout 30)" (get-in (ev/take (sub :chan)) [:data :args :code]))))
    (try (worker/kernel-test-crash k) ([_] nil))
    (def r2 (runtime/wait-task rt (t2 :id) 10))
    (is= "failed" (r2 :status))
    (is (string/find "kernel crashed: " (r2 :error)) (r2 :error))
    # Rebuilt from the transcript, with a fresh kernel and the reset notice.
    (var topics @[])
    (while (not (index-of "agent/c1/recovered" topics))
      (array/push topics ((ev/with-deadline 5 (ev/take (sub :chan))) :topic)))
    (is (index-of "agent/c1/crashed" topics))
    # The crashed kernel's host call (the cell's 30 s receive) ended with it.
    (is= @{} (k :host-calls))
    (is= 1 (length (runtime/crashes rt)))
    (def t3 (runtime/prompt rt "c1" "three"))
    (is= "done" ((runtime/wait-task rt (t3 :id) 10) :status))
    (is (string/find "unknown symbol x" (get-in (last (filter |(= ($ :role) :tool) ((e :session) :messages))) [:text])))
    (is (find |(= ($ :text) session/kernel-reset-notice) ((e :session) :messages)))))

(deftest the-release-binary-opens-no-test-seam
  # The release binary binds :prime-agent-standalone in the root environment
  # (csrc/standalone.c); the worker loaded under it is not a test build.
  (put root-env :prime-agent-standalone true)
  (def released (defer (put root-env :prime-agent-standalone nil)
                  (dofile (string (os/cwd) "/src/kernel/worker.janet"))))
  (is= false ((released 'test-build) :value))
  (def k (((released 'open-kernel) :value) {:scope (types/make-scope :cwd tmp) :extra {:test-seams true}}))
  (defer ((get-in released ['close-kernel :value]) k)
    (is= "compile error: unknown symbol test-crash" ((((released 'kernel-eval) :value) k "(test-crash)") :error))))

# ------------------------------------------------------------------
# Retries

(defn flaky-anthropic
  "A server that answers `failures` requests with 529, then a short answer."
  [failures]
  (var n 0)
  (def server
    (http/serve "127.0.0.1" 0
                (fn [req]
                  (++ n)
                  (if (<= n failures)
                    {:status 529 :body `{"error":{"message":"overloaded"}}`}
                    {:status 200 :headers {"Content-Type" "text/event-stream"}
                     :body (string/join (map |(string "data: " $ "\n\n")
                                             [`{"type":"message_start","message":{"usage":{"input_tokens":1}}}`
                                              `{"type":"content_block_start","index":0,"content_block":{"type":"text"}}`
                                              `{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"fine"}}`
                                              `{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}`
                                              `{"type":"message_stop"}`]))}))))
  [server (string "http://127.0.0.1:" (in (net/localname server) 1))])

(defn anthropic-session [base events]
  (agent/open-session {:scope (types/make-scope :cwd tmp :env {"ANTHROPIC_API_KEY" "k" "ANTHROPIC_BASE_URL" base})
                       :model "claude-haiku-5-5" :retry-base 0.01 :max-retries 3
                       :on-event |(when (= ($ :type) :retry) (array/push events ($ :attempt)))}))

(deftest overloaded-requests-are-retried-with-backoff
  (def [server base] (flaky-anthropic 2))
  (def events @[])
  (def s (anthropic-session base events))
  (defer (do (agent/close-session s) (:close server))
    (is= "fine" ((agent/run-turn s "hi") :text))
    (is= @[1 2] events)))

(deftest retries-give-up-and-can-be-aborted
  (def [server base] (flaky-anthropic 100))
  (def s (anthropic-session base @[]))
  (defer (do (agent/close-session s) (:close server))
    (throws (agent/run-turn s "hi") "returned 529")
    (put s :retry-base 30)
    (ev/go (fn [] (ev/sleep 0.2) (agent/abort-retry s)))
    (def t0 (os/clock :monotonic))
    (throws (agent/run-turn s "again") "retry aborted")
    (is (< (- (os/clock :monotonic) t0) 5)))
  (is (not (agent/retryable? "provider: x returned 400: bad request")))
  (is (agent/retryable? "provider: x returned 503: down")))

# ------------------------------------------------------------------
# History and the session commands

(deftest history-is-searchable-from-a-cell
  (def dir (fresh-dir "hist"))
  (def st (log/open (string dir "/agent.wal")))
  (def a (session/open st "h1" {:dir dir :create true :cwd tmp :model "faux"
                                :script @[{:text "The zebra codename is BLUEFIN."}]}))
  (session/turn st a "what is the codename?")
  (session/close a)
  (def b (session/open st "h2" {:dir dir :create true :cwd tmp :model "faux"
                                :script @[{:code `(map |[($ :session) ($ :role)] (history-read :search "bluefin"))`}
                                          {:code `(length (history-read :session "h1"))`}
                                          {:text "ok"}]}))
  (defer (session/close b)
    (session/turn st b "search")
    (def [found n] (map |($ :text) (filter |(= ($ :role) :tool) (b :messages))))
    (is= `@[("h1" :assistant)]` found)
    (is= "2" n)))

(deftest session-commands-over-rpc
  (def dir (fresh-dir "cmds"))
  (spit (string dir "/settings.json") (json/encode {:allowedModels ["faux" "claude-haiku-5-5"] :checkpoints true}))
  (def rt (runtime/make-runtime dir))
  (def conn (rpc/make-conn (fn [_] nil)))
  (defn call [m p] (table/to-struct (rpc/dispatch rt conn {:id 1 :method m :params p})))
  (def work (fresh-dir "cmds-work"))
  (defer (runtime/shutdown rt)
    (def id ((call "session.create" {:cwd work :model "faux" :script [{:text "hello"} {:text "again"}]}) :result))
    (def sid (id :id))
    (runtime/wait-task rt (((call "session.prompt" {:id sid :text "hi"}) :result) :id) 10)
    (def sm (call "session.set_model" {:id sid :model "claude-haiku-5-5"}))
    (is= {:id 1 :result "claude-haiku-5-5"} sm)
    # The switch is the next session's model and heads the recent models.
    (is= {:defaultProvider "anthropic" :defaultModel "claude-haiku-5-5" :recentModels ["anthropic/claude-haiku-5-5"]}
         (table/to-struct (tabseq [k :in [:defaultProvider :defaultModel :recentModels]]
                            k (get (json/decode (slurp (string dir "/settings.json"))) k))))
    (is (string/find "blocked by the daemon model allowlist" ((call "session.set_model" {:id sid :model "gpt-4.1"}) :error)))
    (is= {:input 0 :output 0 :model "claude-haiku-5-5" :cost 0} ((call "session.usage" {:id sid}) :result))
    (is= @[] ((call "session.children" {:id sid}) :result))
    # The turn's workspace before it and as it settled.
    (is= 2 (length ((call "session.checkpoints" {:id sid}) :result)))
    (def fork ((call "session.fork" {:id sid}) :result))
    # The copy is a session of its own, opened with a fresh kernel.
    (is= ["hi" "hello" session/kernel-reset-notice]
         (tuple/slice (map |($ :text) ((call "session.messages" {:id (fork :id)}) :result))))
    # On the faux model again, it answers from what its source's script had left.
    (call "session.set_model" {:id (fork :id) :model "faux"})
    (is= "again" (get-in (runtime/wait-task rt (((call "session.prompt" {:id (fork :id) :text "and?"}) :result) :id) 10)
                         [:result :text]))
    (is= {:id 1 :result []} (call "crashes.list" {}))))

(deftest slash-commands-parse
  (is= nil (commands/parse "hello"))
  (is= {:method "session.compact" :params {:focus "the API names"} :name "compact"} (commands/parse "/compact the API names"))
  (is= {:local :quit :name "quit"} (commands/parse "/quit"))
  (is (string/find "unknown command /nope" ((commands/parse "/nope") :error)))
  (is= "now in s2" (commands/render-answer "clone" {:id "s2"}))
  (is (string/find "/restore" (commands/help-text))))

(report)
