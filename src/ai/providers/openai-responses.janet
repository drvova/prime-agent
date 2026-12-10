# OpenAI Responses API: the request (input items, reasoning with encrypted
# content replayed, store off) and the SSE stream parser.
#
# A call id is "<call_id>|<item_id>": the Responses API pairs a function
# call's item id with its reasoning item, so both are kept. A reasoning
# item is kept whole (as JSON) in the thinking block's :signature and sent
# back unchanged on the next turn of the same model.

(import ../turn :as turn)
(import ../../std/json :as json)

(defn- split-id [id]
  (if-let [i (string/find "|" id)]
    [(string/slice id 0 i) (let [item (string/slice id (inc i))] (unless (empty? item) item))]
    [id nil]))

(defn- input-content [m]
  [;(if (empty? (get m :text "")) [] [{:type "input_text" :text (m :text)}])
   ;(map |{:type "input_image" :detail "auto" :image_url (string "data:" ($ :mime) ";base64," ($ :data))}
         (get m :images []))])

(defn convert-messages
  "The Responses `input` items for a system prompt and a conversation."
  [system messages model]
  (def out @[])
  (when system (array/push out {:role (if (model :reasoning) "developer" "system") :content system}))
  (var msg-index 0)
  (each m (turn/transform-messages messages model)
    (case (m :role)
      :user (array/push out {:role "user" :content (input-content m)})
      :assistant
      (do
        (each t (get m :thinking [])
          (when-let [item (try (json/decode (get t :signature "")) ([_] nil))]
            (when (dictionary? item) (array/push out item))))
        (unless (empty? (get m :text ""))
          (array/push out {:type "message" :role "assistant" :status "completed"
                           :id (string "msg_" msg-index)
                           :content [{:type "output_text" :text (m :text) :annotations []}]}))
        (each c (get m :calls [])
          (def [call-id item-id] (split-id (c :id)))
          # Another model's item ids would be paired against reasoning this
          # endpoint never saw, so only the same model's are sent.
          (array/push out (struct :type "function_call" :call_id call-id :name "eval"
                                  :arguments (json/encode-string {:code (c :code)})
                                  # nil drops the key from the struct.
                                  :id (when (turn/same-model? m model) item-id))))
        (++ msg-index))
      :tool
      (do (array/push out {:type "function_call_output" :call_id (first (split-id (m :id)))
                           :output (if (empty? (get m :text "")) "(see attached image)" (m :text))})
        (unless (empty? (get m :images []))
          (array/push out {:role "user" :content (input-content (merge m {:text "Attached image(s) from tool result:"}))})))))
  out)

(defn build-params
  "The request body for one turn."
  [model request]
  (def params @{:model (model :id) :stream true :store false
                :input (convert-messages (request :system) (request :messages) model)
                :tools [{:type "function" :name "eval" :description turn/eval-tool-doc
                         :parameters turn/eval-schema :strict false}]})
  (when-let [n (request :max-tokens)] (put params :max_output_tokens n))
  (when-let [t (request :temperature)] (put params :temperature t))
  # GitHub Copilot refuses the field itself, whatever its value.
  (when-let [tier (and (not= (model :provider) :github-copilot) (request :service-tier))]
    (put params :service_tier tier))
  (when-let [id (request :session-id)]
    (unless (= (request :cache-retention) :none) (put params :prompt_cache_key id)))
  (when (model :reasoning)
    (def level (request :thinking))
    (if (and level (not= level :off))
      (do (put params :reasoning {:effort (case level :minimal "minimal" :max "xhigh" (string level))
                                  :summary "auto"})
        (put params :include ["reasoning.encrypted_content"]))
      (unless (= (model :provider) :github-copilot) (put params :reasoning {:effort "none"}))))
  (table/to-struct params))

(defn- joined-texts [parts]
  (string/join (filter identity (map |(turn/present (get $ :text)) (or (turn/present parts) []))) "\n\n"))

(def- stop-reasons {"completed" :stop "in_progress" :stop "queued" :stop "incomplete" :length})

(defn parse-stream
  ```Read a Responses SSE stream into a turn result. Raises on an `error` or
  `response.failed` event, and on a response that ends failed.```
  [next-event model on-event]
  (def text @"")
  (def thinking @[])
  (def calls @[])
  (def slots @{})
  (def usage (turn/new-usage))
  (var stop nil)
  (var raw-stop nil)
  (while (def ev (next-event))
    (unless (or (= (ev :data) "") (= (ev :data) "[DONE]"))
      (def d (json/decode (ev :data)))
      (def i (d :output_index))
      (case (d :type)
        "response.output_item.added"
        (let [item (d :item)]
          (put slots i @{:type (item :type) :args @"" :text @""}))
        "response.reasoning_summary_text.delta"
        (when-let [s (slots i)] (buffer/push (s :text) (d :delta)) (on-event {:type :thinking :delta (d :delta)}))
        "response.reasoning_text.delta"
        (when-let [s (slots i)] (buffer/push (s :text) (d :delta)) (on-event {:type :thinking :delta (d :delta)}))
        "response.reasoning_summary_part.done"
        (when-let [s (slots i)] (buffer/push (s :text) "\n\n"))
        "response.output_text.delta"
        (do (buffer/push text (d :delta)) (on-event {:type :text :delta (d :delta)}))
        "response.refusal.delta"
        (do (buffer/push text (d :delta)) (on-event {:type :text :delta (d :delta)}))
        "response.function_call_arguments.delta"
        (when-let [s (slots i)] (buffer/push (s :args) (d :delta)))
        "response.output_item.done"
        (let [item (d :item) s (get slots i @{:args @"" :text @""})]
          (put slots i nil)
          (case (item :type)
            "reasoning"
            (let [summary (joined-texts (item :summary)) content (joined-texts (item :content))]
              (array/push thinking {:text (cond (not (empty? summary)) summary
                                                (not (empty? content)) content
                                                (string/trimr (string (s :text))))
                                    :signature (json/encode-string item)}))
            "function_call"
            (let [args (let [a (turn/present (item :arguments))] (if (and a (not (empty? a))) a (string (s :args))))
                  input (if (empty? args) {} (json/decode args))
                  call {:id (string (item :call_id) "|" (item :id)) :code (get input :code "")}]
              (array/push calls call)
              (on-event {:type :call :id (call :id) :code (call :code)}))
            nil))
        "response.completed" (let [r (d :response)] (set raw-stop (r :status)))
        "response.incomplete" (let [r (d :response)] (set raw-stop (r :status)))
        "error" (errorf "provider: Responses error %s: %s" (get d :code "") (get d :message ""))
        "response.failed"
        (let [r (get d :response {}) e (turn/present (r :error))]
          (errorf "provider: response failed: %s"
                  (cond e (string (get e :code "unknown") ": " (get e :message "no message"))
                        (turn/present (get-in r [:incomplete_details :reason])) (string "incomplete: " (get-in r [:incomplete_details :reason]))
                        "unknown error (no error details in response)")))
        nil)
      (when-let [u (and (index-of (d :type) ["response.completed" "response.incomplete"])
                        (turn/present (get-in d [:response :usage])))]
        (def cached (or (turn/present (get-in u [:input_tokens_details :cached_tokens])) 0))
        (put usage :input (- (get u :input_tokens 0) cached))
        (put usage :cache-read cached)
        (put usage :output (get u :output_tokens 0)))))
  (when raw-stop
    (set stop (get stop-reasons raw-stop :error))
    (when (= stop :error) (errorf "provider: the response ended %s" raw-stop)))
  (when (and (not (empty? calls)) (or (nil? stop) (= stop :stop))) (set stop :tool-use))
  (def u (table/to-struct usage))
  {:message (table/to-struct (merge {:role :assistant :text (string text) :calls (tuple/slice calls)
                                     :model (model :id) :api (model :api)}
                                    (if (empty? thinking) {} {:thinking (tuple/slice thinking)})))
   :usage u :stop (or stop :stop) :cost (turn/cost model u)})

(defn stream-turn
  "Run one turn against a Responses endpoint."
  [target request on-event]
  (def model (target :model))
  (turn/stream target "/responses"
               (merge {"Authorization" (string "Bearer " (target :key))}
                      (get model :headers {}) (get request :headers {}))
               (build-params model request) request on-event
               |(parse-stream $0 model $1)))
