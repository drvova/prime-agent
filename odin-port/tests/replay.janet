# Replay of interrupted turns from the live loop (agent/model.janet replay-messages, Rust
# pa-ai transform_messages.rs). A session is cancelled while streaming (partial text and a
# call), stopped while a tool ran (one call of two answered), hit by a provider error
# mid-turn and given a call without a name; the history keeps all of it exactly, and the
# next request is the one Rust sends for that history (compat.json "chat-interrupted",
# recorded by compat-harness.rs), the model's view of it served back by the fixture server.
(def port (or (os/getenv "PRIME_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def dir (string (or (os/getenv "TMPDIR") "/tmp") "/prime-replay-" (os/time) "-"
                 (math/floor (* 1e9 (math/random)))))

(def server (os/spawn [(os/getenv "PRIME_ODIN") "agent/json.janet" "tests/http-server.janet"] :p))
(defer (do (os/proc-kill server) (os/proc-wait server)
         (each name (or (os/dir dir) []) (os/rm (string dir "/" name)))
         (when (os/stat dir) (os/rmdir dir)))
  (os/mkdir dir)
  (var ready false)
  (for attempt 0 200
    (unless ready
      (set ready (= 200 ((http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)))
      (unless ready (os/sleep 0.025))))
  (assert ready "fixture server did not start")

  (def registry (new-provider-registry))
  (eachp [id protocol] protocols (define-protocol registry id protocol))
  (define-provider registry {:id :openai :protocol :openai-chat :endpoint (string origin "/interrupt/v1")
                             :credential "PRIME_TEST_KEY" :models {"m" {:reasoning false}}})
  # add answers a=2 and stops the session (signal 4, which no tool runner traps) otherwise:
  # as a session killed while that call ran, it leaves the call without a result.
  (def add {:name "add" :description "Add." :params [[:a :integer true] [:b :integer false]]
            :run (fn [args] (if (= 2 (args :a)) (string (+ (args :a) (args :b))) (signal 4 :stopped)))})
  (def log (string dir "/session.jdn"))
  (defn agent []
    @{:context (open-context log) :model "m" :system "be exact" :max-tokens 1000 :budget 4
      :tools @{"add" add}
      :call (fn [request on-event] (provider-call registry :openai request :on-event on-event))})
  (defn stopped-turn [prompt]
    (def f (fiber/new |(agent-turn (agent) prompt) :4))
    (def value (resume f))
    (assert (and (= :stopped value) (= :user4 (fiber/status f))) (string/format "%q" value)))

  # Cancelled while streaming, once the call arrived: partial text and the call are kept.
  (def cancelled (agent-turn (agent) "add 2 and 3"
                             :on-event |(when (= :tool-call ($ :type)) :cancel)))
  (assert (= :aborted (cancelled :status)) (string/format "%q" cancelled))
  # Stopped while the second of two calls ran.
  (stopped-turn "try again")
  # A provider error after some text.
  (def failed (agent-turn (agent) "go on"))
  (assert (= :error (failed :status)) (string/format "%q" failed))
  (assert (= "overloaded" (get-in failed [:message :error-message])))
  # A call without a name (answered "unknown tool"), then a call the stop leaves unanswered.
  (stopped-turn "once more")

  # The history is exact: every turn as it ended, with what it produced.
  (def history (map |($ :message) ((open-context log) :history)))
  (defn shape [m] [(m :role) (m :stop) (or (m :id) (map |(or ($ :id) ($ :text)) (m :content)))])
  (assert (deep= @[[:user nil @["add 2 and 3"]]
                   [:assistant :aborted @["partial" "call_a"]]
                   [:user nil @["try again"]]
                   [:assistant :tool-use @["calling" "call_1" "call_2"]]
                   [:tool-result nil "call_1"]
                   [:user nil @["go on"]]
                   [:assistant :error @["half an answer"]]
                   [:user nil @["once more"]]
                   [:assistant :tool-use @["call_3"]]
                   [:tool-result nil "call_3"]
                   [:assistant :tool-use @["call_4"]]]
                 (map shape history))
          (string/format "%q" (map shape history)))
  (assert (= `{"a":2}` (json-encode (get-in history [1 :content 1 :arguments]))) "the cancelled call is kept whole")

  # The next turn's request, as the model received it, is the one Rust sends. (Rust sends
  # null content for an assistant turn without text, the port "": a documented deviation.)
  (def final (agent))
  (put final :tools @{})
  (def answer (agent-turn final "thanks"))
  (assert (= :complete (answer :status)) (string/format "%q" answer))
  (def sent (json-decode (text-of (get-in answer [:message :content]))))
  (def rust (get (find |(= "chat-interrupted" ($ :name)) (json-decode (read-fixture "parity/compat.json"))) :body))
  (each m (rust :messages)
    (when (and (= "assistant" (m :role)) (nil? (m :content))) (put m :content "")))
  (assert (deep= rust sent) (string/format "request differs from Rust:\nwant %j\ngot  %j" rust sent))
  # Replay never rewrote the history.
  (assert (= 13 (length ((open-context log) :history)))))

(print "Interrupted turn replay tests passed")
