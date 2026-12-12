# OpenAI Responses API: the request (input items, reasoning with encrypted
# content replayed, store off) and the SSE stream parser.
#
# A call id is "<call_id>|<item_id>": the Responses API pairs a function
# call's item id with its reasoning item, so both are kept. The output
# message's item id is kept as the reply's :text-id and replayed as its id
# (an id past 64 characters as a short hash of it), so a replayed reply
# reads as the server sent it: a websocket continuation compares them. A reasoning
# item is kept whole (as JSON) in the thinking block's :signature and sent
# back unchanged on the next turn of the same model.
#
# The Codex and Azure providers reuse the conversion and the stream parser;
# the provider variants live here: xAI replays its reasoning items without
# their status, always asks for their encrypted content and must end with a
# terminal event; GitHub Copilot takes neither a service tier nor a
# "reasoning off" field.

(import ../turn :as turn)
(import ../../std/json :as json)
(import ../../std/short_hash :as short-hash)
(import ../../std/http :as http)
(import ../responses-websocket :as ws)
(import ../endpoint-discovery :as endpoint-discovery)

(defn- split-id [id]
  (if-let [i (string/find "|" id)]
    [(string/slice id 0 i) (let [item (string/slice id (inc i))] (unless (empty? item) item))]
    [id nil]))

(defn- input-content [m]
  [;(if (empty? (get m :text "")) [] [{:type "input_text" :text (m :text)}])
   ;(map |{:type "input_image" :detail "auto" :image_url (string "data:" ($ :mime) ";base64," ($ :data))}
         (get m :images []))])

(def native-compaction-format
  "The format name of a stored `/responses/compact` output." "openai-responses-compact")

(def- native-compaction-families
  "The model families the compact endpoint's reference names."
  ["gpt-5" "gpt-6" "gpt-4.1" "o3"])

(defn native-compaction?
  ```Whether the Responses compact endpoint serves `model`: its
  `compat.supportsNativeCompaction` when set, else the documented families
  on OpenAI's own provider (the endpoint is documented for its API only).```
  [model]
  (def declared (get-in model [:compat :supportsNativeCompaction]))
  (if (boolean? declared)
    declared
    (and (= (model :provider) :openai) (= (model :api) "openai-responses")
         (truthy? (some |(string/has-prefix? $ (model :id)) native-compaction-families)))))

(defn- replayed
  # The stored compact output the conversation's first message replays to
  # `model`: only to the model that wrote it, while the endpoint serves it.
  [messages model]
  (def native (get (first messages) :native))
  (when (and native (= (get (first messages) :role) :user) (native-compaction? model)
             (= (native :format) native-compaction-format) (= (native :provider) (string (model :provider)))
             (= (native :api) (model :api)) (= (native :model) (model :id)))
    native))

(defn convert-messages
  ```The Responses `input` items for a system prompt and a conversation; the
  system prompt is left out when `include-system` is false (Codex sends it
  as `instructions`). A compaction summary that carries the compact
  endpoint's output (:native {:format :provider :api :model :payload
  :companion}) is sent to the model that wrote it as those items, unpruned,
  then its companion text (what the harness added to the summary); any
  other model reads the summary's text.```
  [system messages model &opt include-system]
  (def out @[])
  (when (and system (not= include-system false))
    (array/push out {:role (if (model :reasoning) "developer" "system") :content system}))
  (var msg-index 0)
  (def transformed (turn/transform-messages messages model))
  (def native (replayed transformed model))
  (eachp [i m] transformed
    (if (and native (zero? i))
      (do (array/concat out (native :payload))
        (unless (empty? (string/trim (get native :companion "")))
          (array/push out {:role "user" :content [{:type "input_text" :text (native :companion)}]})))
    (case (m :role)
      :user (array/push out {:role "user" :content (input-content m)})
      :assistant
      (do
        (each t (get m :thinking [])
          (when-let [item (try (json/decode (get t :signature "")) ([_] nil))]
            (when (dictionary? item)
              (array/push out (if (= (model :provider) :xai) (table/to-struct (put (merge item) :status nil)) item)))))
        (unless (empty? (get m :text ""))
          (array/push out {:type "message" :role "assistant" :status "completed"
                           :id (if-let [id (and (turn/same-model? m model) (m :text-id))]
                                 (if (> (length id) 64)
                                   (string "msg_" (short-hash/short-hash id))
                                   id)
                                 (string "msg_" msg-index))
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
          (array/push out {:role "user" :content (input-content (merge m {:text "Attached image(s) from tool result:"}))}))))))
  out)

(def tools
  "The Responses tool list: the one eval function."
  [{:type "function" :name "eval" :description turn/eval-tool-doc :parameters turn/eval-schema :strict false}])

(defn reasoning-params
  ```The reasoning fields of a request at the request's thinking level
  (clamped to the model): {:reasoning {:effort :summary} :include [...]}
  when it thinks; with thinking off, {:reasoning {:effort <off name>}}
  unless the model's map rules "off" out or the provider is GitHub
  Copilot (which refuses the field); {} for a model that cannot think.
  xAI always asks for the encrypted reasoning.```
  [model request]
  (if (turn/supports-thinking? model)
    (let [level (turn/clamp-thinking model (request :thinking))
          copilot (= (model :provider) :github-copilot)
          xai (if (= (model :provider) :xai) {:include ["reasoning.encrypted_content"]} {})]
      (if (= level :off)
        (table/to-struct
          (merge (if (or copilot (= :null (get-in model [:thinking-levels :off]))) {}
                   {:reasoning {:effort (get-in model [:thinking-levels :off] "none")}})
                 xai))
        {:reasoning {:effort (turn/thinking-name model level) :summary "auto"}
         :include ["reasoning.encrypted_content"]}))
    {}))

(defn build-params
  ```The request body for one turn. `model-name` replaces the model id in
  the body (an Azure deployment).```
  [model request &opt model-name]
  (def params @{:model (or model-name (model :id)) :stream true :store false
                :input (convert-messages (request :system) (request :messages) model)
                :tools tools})
  (when-let [n (request :max-tokens)] (put params :max_output_tokens n))
  (when-let [t (request :temperature)] (put params :temperature t))
  # GitHub Copilot refuses the field itself, whatever its value.
  (when-let [tier (and (not= (model :provider) :github-copilot) (request :service-tier))]
    (put params :service_tier tier))
  (when-let [id (request :session-id)]
    (unless (= (request :cache-retention) :none) (put params :prompt_cache_key id)))
  (when-let [tier (request :service-tier)]
    (unless (= (model :provider) :github-copilot) (put params :service_tier tier)))
  (table/to-struct (merge params (reasoning-params model request))))

(defn- joined-texts [parts]
  (string/join (filter identity (map |(turn/present (get $ :text)) (or (turn/present parts) []))) "\n\n"))

(defn- attach-encrypted
  # xAI sends a reasoning item's encrypted content only in the completed
  # response: it joins the stored item with the same id that lacks it.
  [thinking response]
  (each item (or (turn/present (response :output)) [])
    (when-let [encrypted (and (= (item :type) "reasoning") (turn/present (item :encrypted_content)))]
      (eachp [i t] thinking
        (def stored (try (json/decode (t :signature)) ([_] nil)))
        (when (and (dictionary? stored) (= (stored :id) (item :id)) (nil? (stored :encrypted_content)))
          (put thinking i (table/to-struct (merge t {:signature (json/encode-string (merge stored {:encrypted_content encrypted}))}))))))))

(def- stop-reasons {"completed" :stop "in_progress" :stop "queued" :stop "incomplete" :length})

(defn parse-stream
  ```Read a Responses SSE stream into a turn result. Raises on an `error` or
  `response.failed` event, and on a response that ends failed; an xAI
  stream must end with a terminal response event. `map-event`, when given,
  rewrites each decoded event first (the Codex endpoint's own forms).```
  [next-event model on-event &opt map-event]
  (def text @"")
  (def thinking @[])
  (def calls @[])
  (def slots @{})
  (def usage (turn/new-usage))
  (var stop nil)
  (var raw-stop nil)
  (var terminal false)
  (var text-id nil)
  (while (def ev (next-event))
    (unless (or (= (string/trim (ev :data)) "") (= (string/trim (ev :data)) "[DONE]"))
      (def d (let [decoded (json/decode (ev :data))] (if map-event (map-event decoded) decoded)))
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
            "message" (set text-id (turn/present (item :id)))
            "function_call"
            (let [args (let [a (turn/present (item :arguments))] (if (and a (not (empty? a))) a (string (s :args))))
                  input (if (empty? args) {} (json/decode args))
                  call {:id (string (item :call_id) "|" (item :id)) :code (get input :code "")}]
              (array/push calls call)
              (on-event {:type :call :id (call :id) :code (call :code)}))
            nil))
        "response.completed" (let [r (d :response)] (set terminal true) (set raw-stop (r :status))
                               (when (= (model :provider) :xai) (attach-encrypted thinking r)))
        "response.incomplete" (let [r (d :response)] (set terminal true) (set raw-stop (r :status)))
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
  (when (and (= (model :provider) :xai) (not terminal))
    (error "provider: xAI Responses stream ended before a terminal response event"))
  (when (turn/present raw-stop)
    (set stop (get stop-reasons raw-stop :error))
    (when (= stop :error) (errorf "provider: the response ended %s" raw-stop)))
  (when (and (not (empty? calls)) (or (nil? stop) (= stop :stop))) (set stop :tool-use))
  (def u (table/to-struct usage))
  {:message (table/to-struct (merge {:role :assistant :text (string text) :calls (tuple/slice calls)
                                     :model (model :id) :api (model :api)}
                                    (if (empty? thinking) {} {:thinking (tuple/slice thinking)})
                                    (if text-id {:text-id text-id} {})))
   :usage u :stop (or stop :stop) :cost (turn/cost model u)})

# ------------------------------------------------------------------
# The websocket mode (src/ai/responses-websocket.janet), shared with Codex

(defn websocket-attempt
  ```One turn over the session's websocket per `profile`: {:url :headers
  :terminals (the events that end a request) :map-event (each decoded
  event, as the parser reads it) :chain-reset? (a raw event rejecting the
  continuation)
  :connect-timeout :max-age :kept-after? (fn [error attempt]: whether a
  request that failed at a terminal event leaves its connection open for the
  next)}. `attempt` (a table) gets :started once an event the user can see
  arrived; an event `chain-reset?` accepts before that raises :chain-reset
  while (attempt :allow-reset), the event kept as (attempt :reset-event).
  The request's continuation rides the connection unless its :transport is
  :websocket. Returns the turn's result; a transport failure raises
  {:transport text}.```
  [target request body attempt on-event profile]
  (def model (target :model))
  (def session (request :session-id))
  (def conn (ws/acquire (profile :url) (profile :headers) session (target :env)
                        :connect-timeout (profile :connect-timeout) :max-age (profile :max-age)))
  (def cached-context (and (conn :cached) (index-of (or (request :transport) :auto) [:auto :websocket-cached])))
  (def sent (ws/cached-body (when cached-context (ws/take-continuation session (conn :id))) body (conn :id)))
  (var response-id nil)
  # Whether the connection stands between two requests' messages: a failure
  # raised at a terminal event leaves nothing of the request unread.
  (var at-boundary false)
  (try
    (do
      (ws/send-request conn sent session)
      (def r (turn/screened-parse
               target request (turn/stall-watch request) (ws/event-reader conn (profile :terminals)) on-event
               |(parse-stream
                  $0 model $1
                  (fn [event]
                    (set at-boundary (truthy? (index-of (event :type) (profile :terminals))))
                    (when (and (attempt :allow-reset) (not (attempt :started)) ((profile :chain-reset?) event))
                      (put attempt :reset-event event)
                      (error :chain-reset))
                    (when (ws/visible-event? event) (put attempt :started true))
                    (when-let [id (turn/present (get-in event [:response :id]))] (set response-id id))
                    ((profile :map-event) event)))))
      # The reply's own items, as the next request's input will hold them.
      (def items (filter |(not= ($ :type) "function_call_output")
                         (convert-messages nil [(r :message)] model false)))
      (ws/release conn true (when (and cached-context response-id)
                              {:body body :response-id response-id :items items :connection-id (conn :id)}))
      r)
    # A failed request's connection is closed unless it failed at a
    # terminal event and the profile keeps it: its continuation goes either
    # way.
    ([err fib]
      (ws/release conn (truthy? (when-let [kept? (and at-boundary (profile :kept-after?))] (kept? err attempt))) nil)
      (propagate err fib))))

(defn- cache-retention-field
  # `prompt_cache_retention: "24h"` for a long retention (the request's,
  # else PI_CACHE_RETENTION=long) on a model whose compat does not refuse it
  # (pa-ai openai_responses `get_prompt_cache_retention`).
  [model request env]
  (def retention (or (request :cache-retention) (if (= "long" (get env "PI_CACHE_RETENTION")) :long :short)))
  (if (and (= retention :long) (not= false (get-in model [:compat :supportsLongCacheRetention])))
    {:prompt_cache_retention "24h"}
    {}))

(def max-connection-age-s "A cached connection is replaced before the server's 60-minute limit." (* 55 60))
(def probe-connect-timeout-s "A probe's handshake gets this long before the request rides SSE." 3)
(def mid-stream-failure-limit "Failures after output in a row that pin a session to SSE." 2)
(def- chain-reset-codes ["previous_response_not_found" "websocket_connection_limit_reached"])

(defn stream-turn
  ```Run one turn against a Responses endpoint: over its websocket mode when
  the transport plan picks it (responses-websocket/plan: the `transport`
  setting, the session, the endpoint's known or probed capability), else
  over SSE. On the websocket (pa-ai openai_responses_transport): a dropped
  continuation is resent whole once; a probe that fails before output
  learns the endpoint lacks the mode and rides SSE silently; another
  transport failure before output pins the session to SSE and rides SSE;
  one after output is the turn's error, two in a row pin the session.```
  [target request on-event]
  (def model (target :model))
  (def session (request :session-id))
  # The session's affinity headers ride every request unless its cache
  # retention is none (`session_id` unless the compat's
  # `sendSessionIdHeader` is false); OpenCode's routing identity is the
  # session's whatever its caching (pa-ai openai_responses `build_headers`).
  (def cache-session (unless (= (request :cache-retention) :none) session))
  (def given (turn/merge-headers {"Authorization" (string "Bearer " (target :key))} (get model :headers {})
                                 (when cache-session
                                   {"session_id" (unless (= false (get-in model [:compat :sendSessionIdHeader])) cache-session)
                                    "x-client-request-id" cache-session})
                                 (get request :headers {})))
  (def headers (if (index-of (model :provider) [:opencode :opencode-go])
                 (turn/merge-headers {"User-Agent" "prime-agent" "x-opencode-session" session} given)
                 given))
  (def params (table/to-struct (merge (build-params model request)
                                      (cache-retention-field model request (get target :env {})))))
  (def base (string/trimr (target :base) "/"))
  (def plan (ws/plan session (or (request :transport) :auto) :wire true :has-session (truthy? session)
                     :demoted (ws/demoted? session) :capability (ws/capability base)))
  (def over-websocket
    (when (plan :websocket)
      (def profile {:url (ws/websocket-url base) :headers headers :max-age max-connection-age-s
                    :connect-timeout (when (plan :probe) probe-connect-timeout-s)
                    :terminals ["response.completed" "response.incomplete" "response.failed" "error"]
                    :chain-reset? |(and (= ($ :type) "error")
                                        (index-of (or (turn/present ($ :code)) (turn/present (get-in $ [:error :code]))) chain-reset-codes))
                    # An error event leaves the connection usable, and so does a
                    # dropped continuation (resent whole on it); a socket
                    # failure, a lifetime limit or a cancel ends it.
                    :kept-after? (fn [err attempt]
                                   (if (= err :chain-reset)
                                     (= "previous_response_not_found"
                                        (or (turn/present (get-in attempt [:reset-event :code]))
                                            (turn/present (get-in attempt [:reset-event :error :code]))))
                                     (and (string? err) (string/has-prefix? "provider:" err))))
                    # A websocket error event nests its code and message, as SSE's does not.
                    :map-event |(if (and (= ($ :type) "error") (dictionary? ($ :error)))
                                  (merge {:code (get-in $ [:error :code]) :message (get-in $ [:error :message])} $)
                                  $)})
      (def body (table/to-struct (-> (merge params) (put :stream nil) (put :background nil))))
      (def attempt @{:started false :allow-reset true})
      (def why |(string (if (dictionary? $) ($ :transport) $)))
      (var outcome nil)
      (while (nil? outcome)
        (def [ok v] (protect (websocket-attempt target request body attempt on-event profile)))
        (cond
          ok (do (ws/note-success session)
               (when (plan :probe) (ws/record-learned base {:websocket true}))
               (set outcome v))
          (= v :chain-reset)
          (do (put attempt :allow-reset false) (ws/count! session :stale-continuation-retries))
          (and (dictionary? v) (v :transport) (attempt :started))
          (do (ws/note-mid-stream-failure session (why v) mid-stream-failure-limit)
            (errorf "provider: the OpenAI websocket failed: %s" (why v)))
          # A probe that failed before output (the socket, or the stream's
          # own error): the endpoint does not serve the mode.
          (and (plan :probe) (not (attempt :started))
               (or (dictionary? v) (and (string? v) (string/has-prefix? "provider:" v))))
          (do (ws/record-learned base {:websocket false}) (ws/count! session :probe-failures) (set outcome :fallback))
          (and (dictionary? v) (v :transport))
          (do (ws/demote session (why v)) (ws/count! session :sse-fallbacks) (set outcome :fallback))
          (error v)))
      (unless (= outcome :fallback) outcome)))
  (or over-websocket
      # A Responses route learned (or upgraded to) that answers 404/405 is
      # missing after all: demoted for the sessions that follow.
      (turn/stream target "/responses" headers params
                   (merge request {:on-response (fn [r]
                                                  (when (index-of (r :status) [404 405]) (endpoint-discovery/demote-route base))
                                                  (when-let [hook (request :on-response)] (hook r)))})
                   on-event |(parse-stream $0 model $1))))

(defn- compact-usage [u]
  (def cached (or (turn/present (get-in u [:input_tokens_details :cached_tokens])) 0))
  {:input (- (or (turn/present (get u :input_tokens)) 0) cached) :output (or (turn/present (get u :output_tokens)) 0)
   :cache-read cached :cache-write 0})

(defn compact
  ```The compact endpoint's compaction of `messages` (`POST
  /responses/compact`): the conversation as `input`, the system prompt as
  `instructions`, the session's cache key. Returns {:native {:format
  :provider :api :model :payload} :usage :cost}, the payload the reply's
  output items, which must hold a `compaction` item; raises "native
  compaction: <why>" otherwise. The items are opaque, so the caller keeps
  a readable summary of its own beside them.```
  [target system messages request]
  (def model (target :model))
  (def url (string (string/trimr (target :base) "/") "/responses/compact"))
  (def body (table/to-struct
              (merge @{:model (model :id) :input (convert-messages nil messages model false)}
                     (if system {:instructions system} {})
                     (if-let [id (and (not= (request :cache-retention) :none) (request :session-id))]
                       {:prompt_cache_key id} {})
                     (cache-retention-field model request (get target :env {})))))
  (def res (http/request "POST" url {:headers (turn/merge-headers {"Content-Type" "application/json"}
                                                                  (get model :headers {}) (get request :headers {})
                                                                  {"Authorization" (string "Bearer " (target :key))})
                                     :body (json/encode-string body)
                                     :proxy (http/proxy-for (target :env) (http/parse-url url))
                                     :timeout turn/stall-timeout}))
  (def reply (try (json/decode (res :body)) ([_] nil)))
  (when (>= (res :status) 400)
    (errorf "native compaction: HTTP %d: %s" (res :status)
            (or (when (dictionary? reply) (turn/present (get-in reply [:error :message]))) "")))
  (unless (dictionary? reply) (error "native compaction: the reply is not JSON"))
  (def output (turn/present (reply :output)))
  (unless (and (indexed? output) (find |(= (get $ :type) "compaction") output))
    (error "native compaction: the reply's output holds no compaction item"))
  (def usage (compact-usage (or (turn/present (reply :usage)) {})))
  {:native {:format native-compaction-format :provider (string (model :provider)) :api (model :api)
            :model (model :id) :payload (tuple/slice output)}
   :usage usage :cost (turn/cost model usage)})
