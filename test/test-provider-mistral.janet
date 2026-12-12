# The Mistral provider (pa-ai providers/mistral.rs tests).
(use ./harness)
(import ./provider_fixtures :as fx)
(import ../src/types :as types)
(import ../src/ai/providers :as providers)
(import ../src/ai/providers/mistral :as mistral)
(import ../src/ai/models :as models)
(import ../src/std/json :as json)
(import ../src/std/short_hash :as short-hash)

(defn mistral-model [id &opt fields]
  (merge {:id id :provider :mistral :api "mistral-conversations" :base-url "https://api.mistral.ai"
          :reasoning true :input ["text"] :context 128000 :max-output 4096 :input-price 0 :output-price 0}
         (or fields {})))

(deftest short-hash-matches-the-reference
  (is= @["k4n83c7h0j2b" "y0biex7f9bbh" "9b5zes1cwdux1"]
       (map short-hash/short-hash ["" "abc" "call_123|item_456"])))

(deftest call-ids-keep-the-mistral-shape-or-are-hashed
  (is= ["abcDEF123" (string/slice (short-hash/short-hash "call123item456") 0 9) (string/slice (short-hash/short-hash "abcDEF123:1") 0 9)]
       [(mistral/derive-call-id "abc-DEF-123" 0) (mistral/derive-call-id "call_123|item_456" 0)
        (mistral/derive-call-id "abcDEF123" 1)]))

(deftest the-reasoning-switch-follows-the-model
  (defn switch [id level]
    (def p (mistral/build-params (mistral-model id) {:thinking level :messages []}))
    [(p :reasoning_effort) (p :prompt_mode)])
  (is= [[nil "reasoning"] ["high" nil] [nil nil]]
       [(switch "magistral-medium-latest" :high) (switch "mistral-small-latest" :medium)
        (switch "magistral-medium-latest" :off)]))

(deftest error-text-follows-the-sdk-wording
  (is= ["Mistral API error (400): {\"message\":\"bad\"}"
        `Mistral API error (400): API error occurred: Status 400. Body: ""`
        `Mistral API error (500): API error occurred: Status 500 Content-Type "text/html; charset=utf-8". Body: ""`
        (string "Mistral API error (413): " (string/repeat "x" 4000) "... [truncated 100 chars]")]
       [(mistral/error-text 400 {} `{"message":"bad"}`)
        (mistral/error-text 400 {"Content-Type" "application/json"} "")
        (mistral/error-text 500 {"content-type" "text/html; charset=utf-8"} "  ")
        (mistral/error-text 413 {} (string/repeat "x" 4100))]))

(def recorded-turn
  (fx/data-lines
    (map json/encode-string
         [{:choices [{:delta {:content [{:type "thinking" :thinking [{:type "text" :text "plan"}]}]}}]}
          {:choices [{:delta {:content "Hi"}}]}
          {:choices [{:delta {:tool_calls [{:index 0 :id "AbC123xyz" :function {:name "eval" :arguments "{\"code\":"}}]}}]}
          {:choices [{:delta {:tool_calls [{:index 1 :function {:arguments "{}"}}
                                           {:index 0 :function {:arguments "\"(+ 1 2)\"}"}}]}}]}
          {:choices [{:delta {} :finish_reason "tool_calls"}] :usage {:prompt_tokens 7 :completion_tokens 3}}])))

(deftest a-mistral-turn-end-to-end-over-http
  (def [server seen base] (fx/sse-server (string recorded-turn "data: [DONE]\n\n")))
  (defer (:close server)
    (models/register (mistral-model "mistral-test" {:base-url base}))
    (def events @[])
    (def r (providers/stream-turn (models/target (types/make-scope :cwd "/tmp" :env {"MISTRAL_API_KEY" "m-key"}) "mistral-test")
                                  {:session-id "sess-1" :messages [{:role :user :text "x"}]}
                                  |(array/push events $)))
    # The call at index 1 never got a name, so it is dropped.
    (is= {:message {:role :assistant :text "Hi" :calls [{:id "AbC123xyz" :code "(+ 1 2)"}] :thinking [{:text "plan"}]
                    :model "mistral-test" :api "mistral-conversations"}
          :usage {:input 7 :output 3 :cache-read 0 :cache-write 0} :stop :tool-use
          :cost {:input 0 :output 0 :cache-read 0 :cache-write 0 :total 0}}
         r)
    (is= @[{:type :thinking :delta "plan"} {:type :text :delta "Hi"} {:type :call :id "AbC123xyz" :code "(+ 1 2)"}] events)
    (def req (first seen))
    (is= ["/v1/chat/completions" "sess-1" "Bearer m-key"]
         [(req :target) (get-in req [:headers "x-affinity"]) (get-in req [:headers "authorization"])])))

(report)
