# OpenAI-compatible Chat Completions: the request and its SSE stream parser.
# Most catalog providers (prime-inference, OpenRouter, DeepSeek, Groq, ...)
# speak this API.

(import ../turn :as turn)
(import ../../std/json :as json)

(defn- user-content [m]
  (def images (get m :images []))
  (if (empty? images)
    (m :text)
    [;(if (empty? (get m :text "")) [] [{:type "text" :text (m :text)}])
     ;(map |{:type "image_url" :image_url {:url (string "data:" ($ :mime) ";base64," ($ :data))}} images)]))

(defn convert-messages
  "The Chat Completions `messages` for a system prompt and a conversation."
  [system messages model]
  (def out @[{:role "system" :content system}])
  (each m (turn/transform-messages messages model)
    (case (m :role)
      :user (array/push out {:role "user" :content (user-content m)})
      :assistant (array/push out (merge {:role "assistant" :content (get m :text "")}
                                        (if (empty? (get m :calls []))
                                          {}
                                          {:tool_calls (map |{:id ($ :id) :type "function"
                                                              :function {:name "eval"
                                                                         :arguments (json/encode-string {:code ($ :code)})}}
                                                            (m :calls))})))
      # Chat Completions tool results are text; images ride a user message after them.
      :tool (do (array/push out {:role "tool" :tool_call_id (m :id) :content (m :text)})
              (unless (empty? (get m :images []))
                (array/push out {:role "user" :content (user-content (merge m {:text "(images from the tool result above)"}))})))))
  out)

(def- stop-reasons {"stop" :stop "length" :length "tool_calls" :tool-use "function_call" :tool-use
                    "content_filter" :error})

(defn parse-stream
  ```Read a Chat Completions SSE stream into a turn result. Reasoning deltas
  (`reasoning_content` or `reasoning`) stream as thinking. `[DONE]` ends
  the stream (a body held open past it is not waited on); a stream that
  ends with neither `[DONE]` nor a finish reason was cut off and raises the
  retryable "unexpected end of stream".```
  [next-event model on-event]
  (def text @"")
  (def reasoning @"")
  (def partial @{})
  (def usage (turn/new-usage))
  (var stop nil)
  (var raw-stop nil)
  (var done false)
  (var ev nil)
  (while (and (not done) (set ev (next-event)))
    (when (= (string/trim (ev :data)) "[DONE]") (set done true))
    (unless (or done (= (ev :data) ""))
      (def d (json/decode (ev :data)))
      (when-let [e (turn/present (d :error))]
        (errorf "provider: stream error: %s" (or (get e :message) (json/encode-string e))))
      (when-let [u (turn/present (d :usage))]
        (def cached (or (turn/present (get-in u [:prompt_tokens_details :cached_tokens])) 0))
        (put usage :input (- (get u :prompt_tokens 0) cached))
        (put usage :cache-read cached)
        (put usage :output (get u :completion_tokens 0)))
      (each choice (or (turn/present (d :choices)) [])
        (def delta (or (turn/present (choice :delta)) {}))
        (when-let [r (turn/present (or (turn/present (delta :reasoning_content)) (delta :reasoning)))]
          (when (string? r)
            (buffer/push reasoning r)
            (on-event {:type :thinking :delta r})))
        (when-let [c (turn/present (delta :content))]
          (buffer/push text c)
          (on-event {:type :text :delta c}))
        (each tc (or (turn/present (delta :tool_calls)) [])
          (def i (get tc :index 0))
          (unless (partial i) (put partial i @{:args @""}))
          (def slot (partial i))
          (when-let [id (turn/present (tc :id))] (put slot :id id))
          (when-let [a (turn/present (get-in tc [:function :arguments]))] (buffer/push (slot :args) a)))
        (when-let [r (turn/present (choice :finish_reason))]
          (set raw-stop r)
          (set stop (get stop-reasons r :stop))))))
  (unless (or done raw-stop)
    (error "provider: Chat Completions stream ended without a finish reason or [DONE] (unexpected end of stream)"))
  (when (= stop :error) (errorf "provider: the model stopped the response: %s" raw-stop))
  (def calls (map (fn [i]
                    (def slot (partial i))
                    (def input (if (empty? (slot :args)) {} (json/decode (slot :args))))
                    {:id (slot :id) :code (get input :code "")})
                  (sort (keys partial))))
  (each c calls (on-event {:type :call :id (c :id) :code (c :code)}))
  (def u (table/to-struct usage))
  {:message (table/to-struct (merge {:role :assistant :text (string text) :calls (tuple/slice calls)
                                     :model (model :id) :api (model :api)}
                                    (if (empty? reasoning) {} {:thinking [{:text (string reasoning)}]})))
   :usage u :stop (or stop :stop) :cost (turn/cost model u)})

(defn reasoning-effort?
  ```Whether a model's endpoint takes `reasoning_effort`: its compat says so,
  else every endpoint but xAI's (Grok), Z.ai's, Moonshot's and the
  Cloudflare AI Gateway's (pa-ai openai_completions `detect_compat`).```
  [model]
  (def base (get model :base-url ""))
  (def said (get-in model [:compat :supportsReasoningEffort]))
  (if (nil? said)
    (not (or (index-of (model :provider) [:xai :zai :moonshotai :moonshotai-cn :cloudflare-ai-gateway])
             (some |(string/find $ base) ["api.x.ai" "api.z.ai" "api.moonshot." "gateway.ai.cloudflare.com"])))
    said))

(defn stream-turn
  "Run one turn against a Chat Completions endpoint."
  [target request on-event]
  (def model (target :model))
  (def body @{:model (model :id) :stream true :stream_options {:include_usage true}
              :messages (convert-messages (request :system) (request :messages) model)
              :tools [{:type "function"
                       :function {:name "eval" :description turn/eval-tool-doc :parameters turn/eval-schema}}]})
  (when-let [n (request :max-tokens)]
    (put body (keyword (get-in model [:compat :maxTokensField]
                               (if (= (model :provider) :openai) "max_completion_tokens" "max_tokens")))
         n))
  (when-let [t (request :temperature)] (put body :temperature t))
  # OpenAI and OpenRouter take a top-level service tier; other gateways may refuse the field.
  (when-let [tier (and (index-of (model :provider) [:openai :openrouter]) (request :service-tier))]
    (put body :service_tier tier))
  (when (and (model :reasoning) (request :thinking) (not= (request :thinking) :off)
             (reasoning-effort? model))
    (put body :reasoning_effort (case (request :thinking) :minimal "low" :xhigh "high" :max "high"
                                  (string (request :thinking)))))
  (turn/stream target "/chat/completions"
               (turn/opencode-headers model (request :session-id)
                                      (turn/merge-headers {"Authorization" (string "Bearer " (target :key))}
                                                          (get model :headers {}) (get request :headers {})))
               (table/to-struct body) request on-event
               |(parse-stream $0 model $1)))
