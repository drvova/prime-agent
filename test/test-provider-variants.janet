# The xAI and GitHub Copilot variants of the Responses request, and the
# chat completions reasoning-effort compatibility rule (pa-ai
# openai_responses.rs and openai_completions.rs tests).
(use ./harness)
(import ./provider_fixtures :as fx)
(import ../src/ai/providers/openai-responses :as responses)
(import ../src/ai/providers/openai-chat :as openai-chat)
(import ../src/std/json :as json)

(defn responses-model [provider &opt fields]
  (merge {:id "m" :provider provider :api "openai-responses" :context 10000 :max-output 100
          :input-price 0 :output-price 0 :reasoning true :input ["text"]}
         (or fields {})))

(deftest reasoning-fields-per-provider-and-level
  # xAI with "off" ruled out thinks at its lowest level instead.
  (defn fields [provider level &opt model-fields]
    (responses/reasoning-params (responses-model provider model-fields) {:thinking level}))
  (is= [{:reasoning {:effort "none"}}
        {:reasoning {:effort "minimal" :summary "auto"} :include ["reasoning.encrypted_content"]}
        {:reasoning {:effort "none"} :include ["reasoning.encrypted_content"]}
        {}
        {:reasoning {:effort "high" :summary "auto"} :include ["reasoning.encrypted_content"]}
        {}]
       [(fields :openai :off)
        (fields :xai :off {:thinking-levels {:off :null :low "low" :high "high"}})
        (fields :xai :off)
        (fields :github-copilot :off)
        (fields :github-copilot :high)
        (fields :openai :high {:reasoning false})]))

(deftest copilot-requests-carry-no-service-tier
  (is= @[nil "priority"]
       (map |((responses/build-params (responses-model $) {:service-tier "priority" :messages []}) :service_tier)
            [:github-copilot :openai])))

(deftest xai-replays-reasoning-without-its-status
  (def item {:id "rs_1" :type "reasoning" :status "completed" :summary [] :encrypted_content "enc"})
  (def message {:role :assistant :text "" :model "m" :api "openai-responses"
                :thinking [{:text "t" :signature (json/encode-string item)}]})
  (is= @[@[{:id "rs_1" :type "reasoning" :summary [] :encrypted_content "enc"}] @[item]]
       (map |(responses/convert-messages nil [message] (responses-model $)) [:xai :openai])))

(deftest xai-streams-need-a-terminal-event-and-attach-encrypted-reasoning
  (def added `{"type":"response.output_item.added","output_index":0,"item":{"id":"rs_1","type":"reasoning","summary":[]}}`)
  (def done `{"type":"response.output_item.done","output_index":0,"item":{"id":"rs_1","type":"reasoning","summary":[{"type":"summary_text","text":"why"}]}}`)
  (throws (responses/parse-stream (fx/sse-events (fx/data-lines [added done])) (responses-model :xai) (fn [_]))
          "xAI Responses stream ended before a terminal response event")
  (def r (responses/parse-stream
           (fx/sse-events (fx/data-lines [added done `{"type":"response.completed","response":{"status":"completed","output":[{"id":"rs_1","type":"reasoning","encrypted_content":"enc"}]}}`]))
           (responses-model :xai) (fn [_])))
  (is= {:id "rs_1" :type "reasoning" :summary [{:type "summary_text" :text "why"}] :encrypted_content "enc"}
       (json/decode (get-in r [:message :thinking 0 :signature]))))

(deftest chat-reasoning-effort-follows-compat-then-the-endpoint
  (is= @[true false false false true false]
       (map openai-chat/reasoning-effort?
            [{:provider :openai :base-url "https://api.openai.com/v1"}
             {:provider :xai :base-url "https://example.test"}
             {:provider :openai :base-url "https://api.z.ai/api/paas/v4"}
             {:provider :custom :base-url "https://gateway.ai.cloudflare.com/v1/a/b"}
             {:provider :xai :base-url "https://api.x.ai/v1" :compat {:supportsReasoningEffort true}}
             {:provider :openai :base-url "https://api.openai.com/v1" :compat {:supportsReasoningEffort false}}])))

(report)
