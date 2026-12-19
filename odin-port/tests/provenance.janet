# Message provenance and what depends on it: every assistant message records its source
# (provider cell, protocol, model) in the durable history, and a request to another model
# replays it as Rust does (agent/model.janet replay-messages; whole-body parity with Rust
# is in tests/compat.janet). Also the prices providers report (providers.janet usage-cost).
(def port (or (os/getenv "PRIME_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def dir (string (or (os/getenv "TMPDIR") "/tmp") "/prime-provenance-" (os/time) "-"
                 (math/floor (* 1e9 (math/random)))))
(defn near [a b] (< (math/abs (- a b)) 1e-9))
(def hello [{:role :user :content [{:type :text :text "hi"}]}])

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

  (def registry (standard-registry))
  (define-provider registry {:id :local :protocol :openai-chat :endpoint (string origin "/v1")
                             :credential "PRIME_TEST_KEY"})
  (define-provider registry {:id :claude-local :protocol :anthropic-messages :endpoint origin
                             :credential "PRIME_TEST_KEY"})

  # A turn through the real transport records its source with the answer, durably.
  (def log (string dir "/session.jdn"))
  (def agent @{:context (open-context log) :model "glm" :budget 1 :tools @{}
               :call (fn [request on-event] (provider-call registry :local request :on-event on-event))})
  (assert (= :complete ((agent-turn agent "7*8?") :status)))
  (def ctx (open-context log))
  (def entry (get (ctx :history) 1))
  (def answer (entry :message))
  (assert (deep= @[:local :openai-chat "glm"] (map answer [:provider :api :model])))
  (assert (= "z-ai/glm-5.3-flash" (get-in entry [:meta :response-model])))
  (def thought (get-in answer [:content 0]))
  (assert (and (= :thinking (thought :type)) (= "reasoning" (thought :signature))))

  (defn body [provider model]
    (json-decode ((provider-request registry provider {:model model :messages (visible-messages ctx)}) :body)))
  # The model that wrote it gets its reasoning back under the field it streamed in, with
  # the structured reasoning details.
  (def same (get-in (body :local "glm") [:messages 1]))
  (assert (= (thought :text) (same :reasoning)))
  (assert (not (empty? (same :reasoning_details))))
  # Another model sees the reasoning as plain text; the redacted details are dropped.
  (def other (get-in (body :local "glm-other") [:messages 1]))
  (assert (and (nil? (other :reasoning)) (nil? (other :reasoning_details))))
  (assert (string/has-prefix? (thought :text) (other :content)))
  # Another protocol likewise: unsigned thinking would otherwise be dropped by Anthropic.
  (def claude (get-in (body :claude-local "claude-x") [:messages 1 :content]))
  (assert (deep= @{:type "text" :text (thought :text)} (first claude)))

  # A message recorded before provenance (old log) replays as it did: thinking kept,
  # tool-call ids normalized for the target (a no-op for the provider's own ids).
  (def old-log (string dir "/old.jdn"))
  (spit old-log (string/format "%j\n%j\n%j\n"
                               [:entry 0 {:role :user :content [{:type :text :text "hi"}]} nil]
                               [:entry 1 {:role :assistant
                                          :content [{:type :thinking :text "old plan" :signature "reasoning"}
                                                    {:type :tool-call :id "call.1|fc_1" :name "eval" :arguments {}}]}
                                {:usage (usage :input 1) :stop :tool-use :model "glm"}]
                               [:entry 2 {:role :tool-result :id "call.1|fc_1" :name "eval"
                                          :content [{:type :text :text "1"}]} nil]))
  (def old (open-context old-log))
  (def old-body (json-decode ((provider-request registry :local {:model "glm" :messages (visible-messages old)}) :body)))
  (assert (= "old plan" (get-in old-body [:messages 1 :reasoning])))
  (assert (= "call_1" (get-in old-body [:messages 1 :tool_calls 0 :id])))
  (assert (= "call_1" (get-in old-body [:messages 2 :tool_call_id])))
  # The same message with provenance from this model keeps its id as streamed.
  (def own (open-context (string dir "/own.jdn")))
  (each {:message message} (old :history)
    (record-entry own (if (= :assistant (message :role))
                        (merge message {:provider :local :api :openai-chat :model "glm"})
                        message)))
  (def own-body (json-decode ((provider-request registry :local {:model "glm" :messages (visible-messages own)}) :body)))
  (assert (= "call.1|fc_1" (get-in own-body [:messages 1 :tool_calls 0 :id])))
  (assert (= "call.1|fc_1" (get-in own-body [:messages 2 :tool_call_id])))

  # xAI on Responses (Rust openai_responses.rs): encrypted reasoning is always included
  # for a reasoning model, and its own reasoning items replay without their status.
  (def xai (new-provider-registry))
  (eachp [id protocol] protocols (define-protocol xai id protocol))
  (define-provider xai {:id :xai :protocol :openai-responses :endpoint "http://127.0.0.1:1"
                        :models {"grok" {:reasoning true}}})
  (def xai-body (json-decode ((provider-request xai :xai
                                {:model "grok"
                                 :messages [;hello {:role :assistant :provider :xai :api :openai-responses :model "grok"
                                                    :content [{:type :thinking :text "t"
                                                               :signature `{"type":"reasoning","id":"rs_1","status":"completed"}`}]}]})
                              :body)))
  (assert (deep= @["reasoning.encrypted_content"] (xai-body :include)))
  (assert (deep= @{:type "reasoning" :id "rs_1"} (get-in xai-body [:input 1])))

  # Reported prices (replayed recorded streams; Rust's openai_completions and anthropic
  # stream tests). OpenRouter's usage.cost replaces the estimate, apportioned like it;
  # its echoed service tier is not applied (the gateway priced it).
  (defn sse [& payloads] (string ;(map |(string "data: " (json-encode $) "\n\n") payloads) "data: [DONE]\n\n"))
  (defn replaying [text] (fn [_ on-chunk] (on-chunk 200 text) {:status 200}))
  (defn chat-usage [extra]
    (sse {:id "g" :model "anthropic/claude-fable-5" :service_tier "priority"
          :choices [{:index 0 :delta {:role "assistant" :content "Hi"}}]}
         {:id "g" :choices [{:index 0 :delta {} :finish_reason "stop"}]
          :usage (merge {:prompt_tokens 50000 :completion_tokens 50000 :total_tokens 100000
                         :prompt_tokens_details {:cached_tokens 0}} extra)}))
  (define-models registry :openrouter {"anthropic/claude-fable-5" {:cost [0.5 0.5 0 0]}})
  (defn openrouter-cost [extra]
    (get-in (provider-call registry :openrouter {:model "anthropic/claude-fable-5" :messages hello}
                           :transport (replaying (chat-usage extra)))
            [:usage :cost]))
  (def estimate (openrouter-cost {}))
  (assert (and (near 0.025 (estimate :input)) (near 0.05 (estimate :total))))
  (def reported (openrouter-cost {:cost 0.07 :is_byok false}))
  (assert (and (near 0.035 (reported :input)) (near 0.035 (reported :output)) (near 0.07 (reported :total))))
  (def byok (openrouter-cost {:cost 0.003 :is_byok true :cost_details {:upstream_inference_cost 0.2}}))
  (assert (and (near 0.1015 (byok :input)) (near 0.203 (byok :total))) "BYOK adds the upstream bill")
  (assert (near 0.05 ((openrouter-cost {:cost 0}) :total)) "a zero cost keeps the estimate")
  (define-models registry :openrouter {"unpriced" {}})
  (def unpriced (get-in (provider-call registry :openrouter {:model "unpriced" :messages hello}
                                       :transport (replaying (chat-usage {:cost 0.07})))
                        [:usage :cost]))
  (assert (and (near 0.035 (unpriced :input)) (near 0.07 (unpriced :total))) "apportioned by tokens")

  # OpenAI's service tiers: priority doubles (gpt-5.5: 2.5 x), flex halves, on OpenAI's
  # Chat endpoint and on Responses.
  (def tiers (new-provider-registry))
  (eachp [id protocol] protocols (define-protocol tiers id protocol))
  (define-provider tiers {:id :openai :protocol :openai-chat :endpoint "http://127.0.0.1:1"
                          :models {"gpt-5.5" {:cost [1.25 10 0 0]} "gpt-5.6" {:cost [1.25 10 0 0]}}})
  (defn tier-cost [model tier]
    (def text (sse {:id "c" :model model :service_tier tier
                    :choices [{:index 0 :delta {:role "assistant" :content "Hi"}}]}
                   {:id "c" :choices [{:index 0 :delta {} :finish_reason "stop"}]
                    :usage {:prompt_tokens 1000000 :completion_tokens 1000000 :total_tokens 2000000}}))
    (get-in (provider-call tiers :openai {:model model :messages hello} :transport (replaying text))
            [:usage :cost]))
  (assert (near 28.125 ((tier-cost "gpt-5.5" "priority") :total)))
  (assert (near 22.5 ((tier-cost "gpt-5.6" "priority") :total)))
  (assert (near 5.625 ((tier-cost "gpt-5.5" "flex") :total)))
  (assert (near 11.25 ((tier-cost "gpt-5.5" "default") :total)))
  (define-models registry :openai {"gpt-tier" {:cost [1.25 10 0 0]}})
  (def responses (string "data: " (json-encode {:type "response.completed"
                                                :response {:id "r" :status "completed" :service_tier "flex"
                                                           :usage {:input_tokens 1000000 :output_tokens 1000000}}})
                         "\n\n"))
  (assert (near 5.625 (get-in (provider-call registry :openai {:model "gpt-tier" :messages hello}
                                             :transport (replaying responses))
                              [:usage :cost :total])))

  # Anthropic: one-hour cache writes cost twice the input price at standard prices.
  (define-models registry :anthropic {"claude-test" {:cost [4 20 0.4 5]}})
  (def anthropic-sse
    (string/join
      [`event: message_start` `data: {"type":"message_start","message":{"id":"msg_1","usage":{"input_tokens":2000,"output_tokens":1,"cache_read_input_tokens":4000,"cache_creation_input_tokens":3000,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":3000}}}}` ""
       `event: content_block_delta` `data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"hi"}}` ""
       `event: message_delta` `data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1000}}` ""
       `event: message_stop` `data: {"type":"message_stop"}` "" ""] "\n"))
  (def cost (get-in (provider-call registry :anthropic {:model "claude-test" :messages hello}
                                   :transport (replaying anthropic-sse))
                    [:usage :cost]))
  (assert (and (near 0.008 (cost :input)) (near 0.02 (cost :output)) (near 0.0016 (cost :cache-read))
               (near 0.024 (cost :cache-write)) (near 0.0536 (cost :total)))
          (string/format "%j" cost)))

(print "Message provenance and reported pricing tests passed")
