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
# {:type :call :id :code}) and returns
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

(def stall-timeout
  ```How long a provider's stream may go without an event before it is cut,
  in seconds: the stream idle timeout Codex CLI keeps. A long prefill or a
  thinking phase that streams no deltas stays well inside it.```
  300)

(defn stream
  ```POST `body` as JSON to the target's base URL plus `path`, asking for an
  event stream, and return `(parse next-event on-event)` over its SSE events
  (its events reach the caller's `on-event` through the loop guard), closing
  the response either way. A non-200 answer raises
  "provider: <url> returned <status>: <body>" (the retry rule reads the
  status), or, when the server asked for a wait (`retry-after.janet`),
  "provider: <url> returned <status> (retry after <ms> ms): <body>". A caller header with the same name (any case) replaces a default.

  The stall watch: a stream that goes `(request :stall-timeout)` seconds
  (default `stall-timeout`) without an event, counting from the request,
  is cut and raises "provider: the stream timed out: it sent nothing for N s
  and was cut", which the retry rule re-issues. Pings carry no content and
  are not progress, so a stream that only pings is cut too.

  The loop guard (`(request :loop-guard)`: :off, :exact or :semantic, by
  default the model family's) reads the thinking and text the stream emits;
  on a loop it cuts the stream and raises "provider: Model output started
  repeating itself (repetition_loop): <what repeated>; cut after N streamed
  bytes", in place of the event that completed the loop.```
  [target path headers body request on-event parse]
  (def url (string (string/trimr (target :base) "/") path))
  (def merged @{})
  (each hs [{"Content-Type" "application/json" "Accept" "text/event-stream"} headers]
    (eachp [k v] hs
      (each old (keys merged) (when (= (string/ascii-lower old) (string/ascii-lower k)) (put merged old nil)))
      (when v (put merged k v))))
  (def timeout (get request :stall-timeout stall-timeout))
  (var progress (os/clock :monotonic))
  # Each read runs on its own task, raced against the time left; a stall
  # cancels the read, which ends its wait on the socket.
  (defn watched [thunk]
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
          (if ok v (error v)))))
  (def res (watched |(http/open "POST" url {:headers merged
                                            :body (json/encode-string body)
                                            :proxy (http/proxy-for (target :env) (http/parse-url url))})))
  (defer ((res :close))
    (unless (= (res :status) 200)
      (def wait (retry-after/wait-ms (res :headers) (res :status) (math/floor (* 1000 (os/clock :realtime)))))
      (errorf "provider: %s returned %d%s: %s" url (res :status)
              (if wait (string " (retry after " wait " ms)") "")
              (watched |(http/read-all (res :next-chunk) (* 1024 1024)))))
    (def next-event (sse/events (res :next-chunk)))
    (def guard (loop-guard/guard (get request :loop-guard (loop-guard/default-level ((target :model) :id)))))
    (defn screen [event]
      (when-let [hit (and guard (loop-guard/observe guard event))]
        (errorf "provider: Model output started repeating itself (repetition_loop): %s; cut after %d streamed bytes"
                hit (guard :streamed))))
    (def result (parse (fn []
                         (def ev (watched next-event))
                         (when (and ev (not= (ev :event) "ping")) (set progress (os/clock :monotonic)))
                         ev)
                       (fn [event] (screen event) (on-event event))))
    (screen {:type :done})
    result))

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
