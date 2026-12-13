# The provider-independent shape of one model turn, shared by every provider.
#
# A conversation is a list of messages:
#   {:role :user :text "..." :images [{:data base64 :mime "image/png"}]}
#   {:role :assistant :text "..." :calls [{:id "..." :code "..."}]
#    :thinking [{:text s :signature s :redacted bool}] :model id :api api}
#   {:role :tool :id "..." :text "..." :images [...] :error bool}
# (:images, :thinking, :model, :api and :error are optional.) The model has
# one tool, `eval`, whose input is Janet code for the kernel. A provider's
# turn emits events ({:type :text :delta s}, {:type :thinking :delta s},
# {:type :call :id :code}, and {:type :prompt-usage :input :cache-read
# :cache-write} when the provider reports the prompt before the reply
# streams, as Anthropic's message_start does) and returns
#   {:message assistant-message :usage usage :stop stop}
# where usage is {:input :output :cache-read :cache-write} (token counts)
# and stop is :stop, :length or :tool-use.

(import ../std/http :as http)
(import ../std/json :as json)
(import ../std/sse :as sse)
(import ./loop-guard :as loop-guard)
(import ./retry_after :as retry-after)

(def eval-tool-doc
  "Run Janet code in this session's persistent kernel. Definitions persist between calls; the result is the last form's value plus anything printed.")

(def eval-schema
  "The JSON Schema of the eval tool's input."
  {:type "object" :properties {:code {:type "string" :description "Janet code to evaluate"}}
   :required ["code"]})

(defn new-usage "A usage record with every count at zero." []
  @{:input 0 :output 0 :cache-read 0 :cache-write 0})

(defn present
  "`v` unless it is nil or JSON null."
  [v]
  (unless (= v :null) v))

(defn merge-headers
  ```Header tables merged left to right: a later header replaces an earlier
  one of the same name in any case, and a nil value removes it.```
  [& tables]
  (def merged @{})
  (each hs tables
    (eachp [k v] (or hs {})
      (each old (keys merged) (when (= (string/ascii-lower old) (string/ascii-lower k)) (put merged old nil)))
      (when v (put merged k v))))
  merged)

(defn opencode-headers
  ```headers with OpenCode's routing identity beneath them for an
  `opencode` or `opencode-go` model (pa-ai opencode_headers): the
  `prime-agent` User-Agent and the session as `x-opencode-session`, each
  skipped when the caller names it in any case or (the session) is
  missing; any other provider's headers as they are.```
  [model session headers]
  (if (index-of (model :provider) [:opencode :opencode-go])
    (merge-headers {"User-Agent" "prime-agent" "x-opencode-session" session} headers)
    headers))

(def stall-timeout
  ```How long a provider's stream may go without an event before it is cut,
  in seconds: the stream idle timeout Codex CLI keeps. A long prefill or a
  thinking phase that streams no deltas stays well inside it.```
  300)

(defn stall-watch
  ```The stall watch of one request: `(watch :read thunk)` runs one read
  raced against the time left since the last progress (`(request
  :stall-timeout)` seconds, default `stall-timeout`), cancelling the read
  and raising "provider: the stream timed out: it sent nothing for N s and
  was cut" when it runs out; `(watch :touch)` marks progress.```
  [request]
  (def timeout (get request :stall-timeout stall-timeout))
  (var progress (os/clock :monotonic))
  {:touch (fn [] (set progress (os/clock :monotonic)))
   # Each read runs on its own task, raced against the time left; a stall
   # cancels the read, which ends its wait on the socket.
   :read (fn [thunk]
           (def left (- (+ progress timeout) (os/clock :monotonic)))
           (def ch (ev/chan 2))
           # The cancelled task's end goes to this channel, not to stderr.
           (def quiet (ev/chan 2))
           (def reader (ev/go (fn [] (ev/give ch (protect (thunk)))) nil quiet))
           (def timer (ev/go (fn [] (ev/sleep (max left 0)) (ev/give ch :stalled)) nil quiet))
           (def got (ev/take ch))
           (if (= got :stalled)
             (do (ev/cancel reader "stalled")
                 (errorf "provider: the stream timed out: it sent nothing for %v s and was cut" timeout))
             (do (ev/cancel timer "read")
                 (def [ok v] got)
                 (if ok v (error v)))))})

(defn screened-parse
  ```Run `(parse next-event on-event)` over the events `next-raw` reads, each
  read under the stall watch `watch` (an event other than a `ping` is
  progress), with the loop guard (`(request :loop-guard)`: :off, :exact or
  :semantic, by default the model family's) reading what the parser emits:
  on a loop it raises "provider: Model output started repeating itself
  (repetition_loop): <what repeated>; cut after N streamed bytes", in place
  of the event that completed the loop. Every transport's events go
  through it (`stream`'s SSE, a websocket's messages).```
  [target request watch next-raw on-event parse]
  (def guard (loop-guard/guard (get request :loop-guard (loop-guard/default-level ((target :model) :id)))))
  (defn screen [event]
    (when-let [hit (and guard (loop-guard/observe guard event))]
      (errorf "provider: Model output started repeating itself (repetition_loop): %s; cut after %d streamed bytes"
              hit (guard :streamed))))
  (def result (parse (fn []
                       (def ev ((watch :read) next-raw))
                       (when (and ev (not= (ev :event) "ping")) ((watch :touch)))
                       ev)
                     (fn [event] (screen event) (on-event event))))
  (screen {:type :done})
  result)

(defn stream
  ```POST `body` as JSON to the target's base URL plus `path`, asking for an
  event stream, and return `(parse next-event on-event)` over its SSE events
  (its events reach the caller's `on-event` through the loop guard), closing
  the response either way. A non-200 answer raises
  "provider: <url> returned <status>: <body>" (the retry rule reads the
  status), or, when the server asked for a wait (`retry-after.janet`),
  "provider: <url> returned <status> (retry after <ms> ms): <body>". A caller header with the same name (any case) replaces a default.

  The stall watch (`stall-watch`): a stream that goes `(request
  :stall-timeout)` seconds (default `stall-timeout`) without an event,
  counting from the request, is cut and raises "provider: the stream timed
  out: it sent nothing for N s and was cut", which the retry rule re-issues.
  Pings carry no content and are not progress, so a stream that only pings
  is cut too. The loop guard: `screened-parse`.

  `error-text`, when given, turns a failed answer's (status headers body)
  into the text the error carries after the status (a provider's own
  wording of its errors); by default the body is the text. `path` is
  appended to the target's base; a provider whose URL carries a query
  passes the whole URL as the base and an empty path. `(request
  :on-response)`, when given, receives {:status :headers} as the response
  arrives, and `(request :on-payload)` the body before it is sent.

  A provider whose stream is not SSE passes `events`, which turns the
  response's next-chunk function into its next-event function (Bedrock's
  event-stream frames); a body that is a string is sent as it is (a
  request signed over its exact bytes).```
  [target path headers body request on-event parse &named error-text events]
  (def url (string (string/trimr (target :base) "/") path))
  (def merged (merge-headers {"Content-Type" "application/json" "Accept" "text/event-stream"} headers))
  (def watch (stall-watch request))
  # The cache seam reads the payload's cache markers (engine/cache-warming).
  (when-let [hook (request :on-payload)] (hook body))
  (def res ((watch :read) |(http/open "POST" url {:headers merged
                                                  :body (if (string? body) body (json/encode-string body))
                                                  :proxy (http/proxy-for (target :env) (http/parse-url url))})))
  (defer ((res :close))
    # Admission reads the status and the rate-limit headers (ai/admission).
    (when-let [hook (request :on-response)] (hook {:status (res :status) :headers (res :headers)}))
    (unless (= (res :status) 200)
      (def text ((watch :read) |(http/read-all (res :next-chunk) (* 1024 1024))))
      (def wait (retry-after/wait-ms (res :headers) (res :status) (math/floor (* 1000 (os/clock :realtime)))))
      (errorf "provider: %s returned %d%s: %s" url (res :status)
              (if wait (string " (retry after " wait " ms)") "")
              (if error-text (error-text (res :status) (res :headers) text) text)))
    (screened-parse target request watch ((or events sse/events) (res :next-chunk)) on-event parse)))

# ------------------------------------------------------------------
# Thinking levels (pa-types thinking_levels.rs)

(def thinking-ladder
  "Every thinking level, weakest to strongest."
  [:off :minimal :low :medium :high :xhigh :max])

(defn supports-thinking?
  ```Whether a model has a thinking surface: its reasoning flag, or a
  thinking-level map naming at least one level (a map of nulls only keeps
  reasoning output and claims nothing).```
  [model]
  (truthy? (or (model :reasoning) (find |(not= $ :null) (values (get model :thinking-levels {}))))))

(defn supported-thinking
  ```The levels a model takes, weakest first: :off alone for a model without
  a thinking surface; otherwise every level its map does not rule out
  (mapped to null), with :xhigh and :max only when the map names them.```
  [model]
  (if (supports-thinking? model)
    (filter (fn [level]
              (def v (get-in model [:thinking-levels level]))
              (cond (nil? v) (not (index-of level [:xhigh :max])) (= v :null) false true))
            thinking-ladder)
    [:off]))

(defn clamp-thinking
  ```The level (nil is :off) clamped to what `model` takes: the nearest higher
  level it takes, else the nearest lower one.```
  [model level]
  (def level (or level :off))
  (def available (supported-thinking model))
  (def i (or (index-of level thinking-ladder) 0))
  (or (when (index-of level available) level)
      (find |(index-of $ available) (array/slice thinking-ladder i))
      (find |(index-of $ available) (reverse (array/slice thinking-ladder 0 i)))
      (first available)
      :off))

(defn thinking-name
  ```The provider's own name for a thinking level: the model's map's value,
  else the level's wire name. nil when the map rules the level out.```
  [model level]
  (def v (get-in model [:thinking-levels level]))
  (cond (= v :null) nil v v (string level)))

(defn same-model?
  "Whether an assistant message was written by `model` (same id and API)."
  [m model]
  (and (= (m :model) (model :id)) (= (m :api) (model :api))))

(defn vision?
  "Whether a model takes image input."
  [model]
  (truthy? (index-of "image" (get model :input ["text"]))))

(def- user-image-placeholder "(image omitted: model does not support images)")
(def- tool-image-placeholder "(tool image omitted: model does not support images)")

(def no-result-text "The synthetic result of a call the conversation never answered." "No result provided")

(defn transform-messages
  ```The conversation as `model` may read it: images go to a placeholder text
  for a model without image input, and another model's thinking becomes
  text (its signature means nothing here; redacted thinking is dropped). A
  call no result answers before the next user or model message (or the
  end) gets a failed `no-result-text` result there, as every API requires
  (pa-ai transform_messages): a copy of a conversation taken while a cell
  runs, `better`'s and a side question's, ends with such a call. A failed
  call's assistant error row is never replayed.```
  [messages model]
  (def vision (vision? model))
  (def answered @[])
  # The calls of the last model message no result has answered yet.
  (var pending [])
  (defn settle []
    (each c pending (array/push answered {:role :tool :id (c :id) :text no-result-text :error true}))
    (set pending []))
  (each m messages
    (cond
      (= (m :role) :tool) (do (set pending (filter |(not= ($ :id) (m :id)) pending))
                            (array/push answered m))
      (and (= (m :role) :assistant) (m :error)) (settle)
      (do (settle)
        (when (= (m :role) :assistant) (set pending (get m :calls [])))
        (array/push answered m))))
  (settle)
  (map (fn [m]
         (case (m :role)
           :assistant
           (if (or (same-model? m model) (empty? (get m :thinking [])))
             m
             (let [visible (filter |(and (not ($ :redacted)) (not (empty? (string/trim (get $ :text "")))))
                                   (m :thinking))
                   text (string/join [;(map |($ :text) visible) ;(if (empty? (get m :text "")) [] [(m :text)])] "\n\n")]
               (merge m {:thinking [] :text text})))
           (if (and (not vision) (not (empty? (get m :images []))))
             (merge m {:images []
                       :text (string (get m :text "") (if (empty? (get m :text "")) "" "\n")
                                     (if (= (m :role) :tool) tool-image-placeholder user-image-placeholder))})
             m)))
       answered))

(defn cost
  ```Dollar cost of a usage record on a model: prices are dollars per million
  tokens. `cache-write-price` overrides the model's cache write price (the
  Anthropic provider's blended five-minute and one-hour rate).```
  [model usage &opt cache-write-price]
  (def parts {:input (* (get model :input-price 0) (get usage :input 0))
              :output (* (get model :output-price 0) (get usage :output 0))
              :cache-read (* (get model :cache-read-price 0) (get usage :cache-read 0))
              :cache-write (* (or cache-write-price (get model :cache-write-price 0)) (get usage :cache-write 0))})
  (def scaled (struct ;(mapcat |[$ (/ (parts $) 1e6)] (keys parts))))
  (table/to-struct (merge scaled {:total (+ ;(values scaled))})))
