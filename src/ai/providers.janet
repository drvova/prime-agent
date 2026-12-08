# Provider-independent streaming of one model turn.
#
# A conversation is a list of messages in one internal shape:
#   {:role :user :text "..."}
#   {:role :assistant :text "..." :calls [{:id "..." :code "..."}]}
#   {:role :tool :id "..." :text "..."}
# The model has one tool, `eval`, whose input is Janet code for the kernel.
# `stream-turn` sends a request, emits events as they arrive
# ({:type :text :delta s}, {:type :call :id :code}) and returns the assistant
# message plus {:usage {:input :output} :stop reason}.

(import ../std/http :as http)
(import ../std/sse :as sse)
(import ../std/json :as json)

(def eval-tool-doc
  "Run Janet code in this session's persistent kernel. Definitions persist between calls; the result is the last form's value plus anything printed.")

(def- eval-schema
  {:type "object" :properties {:code {:type "string" :description "Janet code to evaluate"}}
   :required ["code"]})

(defn- post-stream [target path headers body]
  (def url (string (target :base) path))
  (def res (http/open "POST" url {:headers (merge {"Content-Type" "application/json"
                                                   "Accept" "text/event-stream"} headers)
                                  :body (json/encode-string body)
                                  :proxy (http/proxy-for (target :env) (http/parse-url url))}))
  (unless (= (res :status) 200)
    (def text (http/read-all (res :next-chunk) (* 1024 1024)))
    ((res :close))
    (errorf "provider: %s returned %d: %s" url (res :status) text))
  res)

# ------------------------------------------------------------------
# Anthropic Messages API

(defn- anthropic-messages [messages]
  (def out @[])
  (each m messages
    (case (m :role)
      :user (array/push out {:role "user" :content [{:type "text" :text (m :text)}]})
      :assistant (array/push out {:role "assistant"
                                  :content [;(if (empty? (get m :text "")) [] [{:type "text" :text (m :text)}])
                                            ;(map |{:type "tool_use" :id ($ :id) :name "eval"
                                                    :input {:code ($ :code)}}
                                                  (get m :calls []))]})
      :tool (let [block {:type "tool_result" :tool_use_id (m :id) :content (m :text)}
                  prev (last out)]
              # Consecutive tool results share one user message.
              (if (and prev (= (prev :role) "user") (= "tool_result" (get-in prev [:content 0 :type])))
                (put out (dec (length out)) {:role "user" :content [;(prev :content) block]})
                (array/push out {:role "user" :content [block]})))))
  out)

(defn- anthropic-turn [target request on-event]
  (def m (target :model))
  (def res (post-stream target "/v1/messages"
                        {"x-api-key" (target :key) "anthropic-version" "2023-06-01"}
                        {:model (m :id) :max_tokens (get request :max-tokens (m :max-output))
                         :system (request :system) :stream true
                         :messages (anthropic-messages (request :messages))
                         :tools [{:name "eval" :description eval-tool-doc :input_schema eval-schema}]}))
  (defer ((res :close))
    (def next-event (sse/events (res :next-chunk)))
    (def text @"")
    (def blocks @{})
    (def calls @[])
    (var usage @{:input 0 :output 0})
    (var stop nil)
    (while (def ev (next-event))
      (unless (= (ev :data) "")
        (def d (json/decode (ev :data)))
        (case (d :type)
          "message_start" (put usage :input (get-in d [:message :usage :input_tokens] 0))
          "content_block_start"
          (let [b (d :content_block)]
            (put blocks (d :index) @{:type (b :type) :id (b :id) :json @""}))
          "content_block_delta"
          (let [delta (d :delta) b (blocks (d :index))]
            (case (delta :type)
              "text_delta" (do (buffer/push text (delta :text))
                             (on-event {:type :text :delta (delta :text)}))
              "input_json_delta" (buffer/push (b :json) (delta :partial_json))
              nil))
          "content_block_stop"
          (let [b (blocks (d :index))]
            (when (= (b :type) "tool_use")
              (def input (if (empty? (b :json)) {} (json/decode (b :json))))
              (def call {:id (b :id) :code (get input :code "")})
              (array/push calls call)
              (on-event (merge {:type :call} call))))
          "message_delta" (do (set stop (get-in d [:delta :stop_reason]))
                            (put usage :output (get-in d [:usage :output_tokens] 0)))
          "error" (errorf "provider: %s" (get-in d [:error :message] (ev :data)))
          nil)))
    {:message {:role :assistant :text (string text) :calls (tuple/slice calls)}
     :usage (table/to-struct usage) :stop stop}))

# ------------------------------------------------------------------
# OpenAI-compatible chat completions

(defn- openai-messages [system messages]
  (def out @[{:role "system" :content system}])
  (each m messages
    (case (m :role)
      :user (array/push out {:role "user" :content (m :text)})
      :assistant (array/push out (merge {:role "assistant" :content (get m :text "")}
                                        (if (empty? (get m :calls []))
                                          {}
                                          {:tool_calls (map |{:id ($ :id) :type "function"
                                                              :function {:name "eval"
                                                                         :arguments (json/encode-string {:code ($ :code)})}}
                                                            (m :calls))})))
      :tool (array/push out {:role "tool" :tool_call_id (m :id) :content (m :text)})))
  out)

(defn- openai-turn [target request on-event]
  (def m (target :model))
  (def res (post-stream target "/v1/chat/completions" {"Authorization" (string "Bearer " (target :key))}
                        {:model (m :id) :stream true :stream_options {:include_usage true}
                         :messages (openai-messages (request :system) (request :messages))
                         :tools [{:type "function"
                                  :function {:name "eval" :description eval-tool-doc :parameters eval-schema}}]}))
  (defer ((res :close))
    (def next-event (sse/events (res :next-chunk)))
    (def text @"")
    (def partial @{})
    (var usage {:input 0 :output 0})
    (var stop nil)
    (while (def ev (next-event))
      (unless (or (= (ev :data) "[DONE]") (= (ev :data) ""))
        (def d (json/decode (ev :data)))
        (when-let [u (d :usage)]
          (unless (= u :null)
            (set usage {:input (get u :prompt_tokens 0) :output (get u :completion_tokens 0)})))
        (each choice (get d :choices [])
          (def delta (get choice :delta {}))
          (when-let [c (delta :content)]
            (unless (= c :null)
              (buffer/push text c)
              (on-event {:type :text :delta c})))
          (each tc (let [t (delta :tool_calls)] (if (or (nil? t) (= t :null)) [] t))
            (unless (partial (tc :index)) (put partial (tc :index) @{:args @""}))
            (def slot (partial (tc :index)))
            (when-let [id (tc :id)] (put slot :id id))
            (when-let [a (get-in tc [:function :arguments])] (buffer/push (slot :args) a)))
          (when-let [r (choice :finish_reason)] (unless (= r :null) (set stop r))))))
    (def calls (map (fn [i]
                      (def slot (partial i))
                      (def input (if (empty? (slot :args)) {} (json/decode (slot :args))))
                      {:id (slot :id) :code (get input :code "")})
                    (sort (keys partial))))
    (each c calls (on-event (merge {:type :call} c)))
    {:message {:role :assistant :text (string text) :calls (tuple/slice calls)}
     :usage usage :stop stop}))

# ------------------------------------------------------------------
# Faux: scripted turns for tests and offline runs

(defn- faux-turn [target request on-event]
  ```Answers from a script held in the request (:script, an array the turns
  are taken from in order). Each scripted turn is {:text s :code s-or-list}.```
  (def script (or (request :script) (error "provider: the faux model has no script")))
  (when (empty? script) (error "provider: the faux script is exhausted"))
  (def step (first script))
  (array/remove script 0)
  (def codes (let [c (get step :code)] (cond (nil? c) [] (string? c) [c] c)))
  (def calls (map (fn [c] {:id (string "call_" (hash c) "_" (length script)) :code c}) codes))
  (when-let [t (step :text)] (on-event {:type :text :delta t}))
  (each c calls (on-event (merge {:type :call} c)))
  {:message {:role :assistant :text (get step :text "") :calls (tuple/slice calls)}
   :usage {:input 0 :output 0} :stop (if (empty? calls) "end_turn" "tool_use")})

(defn stream-turn
  ```Run one model turn. `request` is {:system s :messages [...] :max-tokens n}
  (plus :script for the faux model); `on-event` receives stream events.```
  [target request &opt on-event]
  (default on-event (fn [_] nil))
  (case (get-in target [:model :provider])
    :anthropic (anthropic-turn target request on-event)
    :openai (openai-turn target request on-event)
    :faux (faux-turn target request on-event)
    (errorf "provider: unknown provider %v" (get-in target [:model :provider]))))
