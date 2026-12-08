(use ./harness)
(import ../src/agent :as agent)
(import ../src/types :as types)
(import ../src/ai/providers :as providers)
(import ../src/ai/models :as models)
(import ../src/std/http :as http)
(import ../src/std/json :as json)
(import ../src/prompt :as prompt)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-agent-" (string/slice (string (os/cryptorand 4)) 0 0) (os/time) (math/floor (* 1000 (os/clock)))))
(os/mkdir tmp)

(defn sse-server
  "A local server answering every POST with these SSE data lines; records requests."
  [lines]
  (def seen @[])
  (def server
    (http/serve "127.0.0.1" 0
                (fn [req]
                  (array/push seen req)
                  {:status 200 :headers {"Content-Type" "text/event-stream"}
                   :body (string/join (map |(string "data: " $ "\n\n") lines))})))
  [server seen (string "http://127.0.0.1:" (in (net/localname server) 1))])

(deftest anthropic-stream-is-parsed
  (def [server seen base]
    (sse-server [`{"type":"message_start","message":{"usage":{"input_tokens":11}}}`
                 `{"type":"content_block_start","index":0,"content_block":{"type":"text"}}`
                 `{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Let me "}}`
                 `{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"look."}}`
                 `{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"tu_1"}}`
                 `{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"code\":\"(+ 1"}}`
                 `{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":" 2)\"}"}}`
                 `{"type":"content_block_stop","index":1}`
                 `{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":7}}`]))
  (defer (:close server)
    (def scope (types/make-scope :cwd tmp :env {"ANTHROPIC_API_KEY" "k" "ANTHROPIC_BASE_URL" base}))
    (def events @[])
    (def r (providers/stream-turn (models/target scope "claude-sonnet-5-5")
                                  {:system "sys" :messages [{:role :user :text "hi"}
                                                            {:role :assistant :text "" :calls [{:id "a" :code "1"}]}
                                                            {:role :tool :id "a" :text "1"}]}
                                  |(array/push events $)))
    (is= {:message {:role :assistant :text "Let me look." :calls [{:id "tu_1" :code "(+ 1 2)"}]}
          :usage {:input 11 :output 7} :stop "tool_use"} r)
    (is= [:text :text :call] (tuple/slice (map |($ :type) events)))
    (def body (json/decode ((first seen) :body)))
    (is= "k" (get-in (first seen) [:headers "x-api-key"]))
    (is= {:type "tool_result" :tool_use_id "a" :content "1"} (get-in body [:messages 2 :content 0]))))

(deftest openai-stream-is-parsed
  (def [server seen base]
    (sse-server [`{"choices":[{"delta":{"content":"ok "}}]}`
                 `{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"eval","arguments":"{\"co"}}]}}]}`
                 `{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"de\":\"(* 2 3)\"}"}}]},"finish_reason":"tool_calls"}]}`
                 `{"choices":[],"usage":{"prompt_tokens":5,"completion_tokens":3}}`
                 "[DONE]"]))
  (defer (:close server)
    (def scope (types/make-scope :cwd tmp :env {"OPENAI_API_KEY" "k" "OPENAI_BASE_URL" base}))
    (is= {:message {:role :assistant :text "ok " :calls [{:id "c1" :code "(* 2 3)"}]}
          :usage {:input 5 :output 3} :stop "tool_calls"}
         (providers/stream-turn (models/target scope "gpt-4.1") {:system "s" :messages [{:role :user :text "x"}]}))))

(deftest a-provider-error-names-the-status
  (def server (http/serve "127.0.0.1" 0 (fn [_] {:status 401 :body "bad key"})))
  (defer (:close server)
    (def base (string "http://127.0.0.1:" (in (net/localname server) 1)))
    (def scope (types/make-scope :cwd tmp :env {"OPENAI_API_KEY" "k" "OPENAI_BASE_URL" base}))
    (throws (providers/stream-turn (models/target scope "gpt-4.1") {:system "s" :messages []})
            "returned 401: bad key")))

(deftest keys-come-from-the-session-scope
  (throws (models/target (types/make-scope :cwd tmp) "claude-opus-5-5") "needs ANTHROPIC_API_KEY"))

(deftest the-loop-runs-cells-until-the-model-answers
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp)
            :script @[{:text "Writing." :code "(fs-write \"out.txt\" (string/ascii-upper prompt))"}
                      {:code "(fs-read \"out.txt\")"}
                      {:text "Done: HELLO."}]}))
  (defer (agent/close-session s)
    (is= {:text "Done: HELLO." :steps 3 :stop :answered} (agent/run-turn s "hello"))
    (is= "HELLO" (string (slurp (string tmp "/out.txt"))))
    (is= {:role :tool :id (get-in s [:messages 3 :calls 0 :id]) :text "\"HELLO\""}
         (get-in s [:messages 4]))))

(deftest end-turn-and-errors-reach-the-model
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp)
            :script @[{:code "(os/exit 1)"} {:code "(end-turn :message \"gave up\")"}]}))
  (defer (agent/close-session s)
    (is= {:text "gave up" :steps 2 :stop :end-turn} (agent/run-turn s "x"))
    (is= "error: compile error: unknown symbol os/exit" (get-in s [:messages 2 :text]))))

(deftest rlm-spawn-runs-a-child-with-a-narrower-reach
  (def child [{:code "(fs-read \"note.txt\")"}
              {:code "(fs-write \"x\" \"y\")"}
              {:code "(end-turn :message (string \"child read: \" (fs-read \"note.txt\")))"}])
  (spit (string tmp "/note.txt") "secret plan")
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp
                                     :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string child)})
            :script @[{:code `(def-agent reader "Reads notes." {:reach :read-only} [t] (string "Task: " t))
                              (rlm-spawn "read the note" :agent reader)`}
                      {:text "ok"}]}))
  (defer (agent/close-session s)
    (agent/run-turn s "go")
    (is= "\"child read: secret plan\"" (get-in s [:messages 2 :text]))
    (is (not (os/stat (string tmp "/x"))) "the read-only child wrote a file")))

(deftest a-background-child-talks-with-its-parent
  (def child [{:code `(agent-send "started" :progress true)
                      (def m (agent-receive :timeout 5))
                      (end-turn :message (string "got: " ((first m) :text)))`}])
  (def events @[])
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string child)})
            :on-event |(when (= ($ :type) :notify) (array/push events ($ :text)))
            :script @[{:code `(def c (rlm-spawn "t" :background true :name "w"))
                              (map |[($ :text) ($ :progress)] (agent-receive :timeout 5))`}
                      {:code `(agent-send "go on" :to c) (def r (agent-wait c :timeout 5)) [(r :name) (r :status) (r :result)]`}
                      {:code `(agent-send "all done" :to "user")`}
                      {:text "ok"}]}))
  (defer (agent/close-session s)
    (agent/run-turn s "go")
    (is= `@[("started" true)]` (get-in s [:messages 2 :text]))
    (is= `("w" :done "got: go on")` (get-in s [:messages 4 :text]))
    (is= @["all done"] events)))

(deftest a-background-child-can-be-cancelled
  (def child [{:code `(while true (+ 1 1))`}])
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string child)})
            :script @[{:code `(def c (rlm-spawn "spin" :background true)) (agent-wait c :timeout 0.3)
                              (agent-cancel c) ((agent-wait c :timeout 5) :status)`}
                      {:text "ok"}]}))
  (defer (agent/close-session s)
    (agent/run-turn s "go")
    (is= ":cancelled" (get-in s [:messages 2 :text]))))

(deftest long-output-is-spilled-and-read-back
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp) :transcript-cap 200 :spill-dir (string tmp "/spill")
            :script @[{:code `(for i 0 100 (print "line " i)) :done`}
                      {:code `(output-read "OUT" :grep "line 42")`}
                      {:code `(output-read "OUT" :start 100 :limit 2)`}
                      {:text "ok"}]}))
  (defer (agent/close-session s)
    # The model reads the handle off the preview; the script stands in for it.
    (def script (s :script))
    (def first-call (first script))
    (put s :script @[first-call {:text "seen"}])
    (agent/run-turn s "go")
    (def preview (get-in s [:messages 2 :text]))
    (is (string/find "line 0\n" preview) preview)
    (is (string/find "line 99\n:done" preview) preview)
    (def handle (first (peg/match ~(* (thru "[") (<- (* "out:" (some (range "09" "af"))))) preview)))
    (is (string/find "chars not shown" preview) preview)
    (put s :script (array/slice (map |(if ($ :code) {:code (string/replace "OUT" handle ($ :code))} $) (slice script 1))))
    (array/insert (s :script) 2 {:text "next"})
    (agent/run-turn s "read")
    (def texts (map |($ :text) (filter |(= ($ :role) :tool) (s :messages))))
    (is= `"43: line 42"` (texts 1))
    (is= `"line 99\n:done"` (texts 2))))

(deftest system-prompt-layers
  (def p (prompt/build {:api-help "(fs-read path)" :cwd "/w" :session-id "s1" :role :child}))
  (is= @["core" "primer" "rules" "session"] (map first (p :layers)))
  (is (string/find "Only false and nil are falsey" (p :text)))
  (is (string/find "You are a sub-agent" (p :text))))

(os/execute ["rm" "-rf" tmp] :p)
(report)
