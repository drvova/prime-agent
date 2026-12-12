# The Responses websocket mode (pa-ai responses_websocket): a session's
# connection kept open between its requests, and the connection-anchored
# continuation that lets a follow-up request send only its new input with
# `previous_response_id`.
#
# A request names its session (`:session-id`): its connection is cached
# for the session and reused while idle for at most `idle-ttl` seconds; a
# request without a session opens a connection of its own and closes it
# after. A request is one `response.create` message; the server answers
# with the Responses stream's events, one JSON text message each, until a
# terminal event. After a request completes, the connection remembers the
# body it sent and the items its reply added (the continuation); the
# session's next request on the same connection whose body is the same but
# for a longer input that starts with those items is sent as the delta.
# A continuation belongs to its connection: another socket cannot resolve
# its `previous_response_id`.
#
# A transport failure (the connection cannot open, closes or ends before a
# terminal event) raises {:transport text}; the provider pins the session
# to SSE (`demote`) and, when it happened before any output, falls back to
# SSE for the request. A connection whose request did not complete is closed, never
# reused.

(import ../std/websocket :as websocket)
(import ../std/http :as http)
(import ../std/json :as json)

(def idle-ttl "Seconds a session's idle connection is kept." (* 5 60))

(def- sessions "session id -> its cached connection" @{})
(def- demoted "session ids pinned to SSE after a websocket failure" @{})
(def- counters "session id -> its request counts" @{})
(var- next-id 0)

(defn count!
  ```Add one to a session's transport count `what` (:websocket-requests,
  :delta-requests, :full-context-requests, :connections-created,
  :connections-reused, :sse-fallbacks, :websocket-failures,
  :stale-continuation-retries).```
  [session what]
  (when session
    (def c (or (counters session) (let [fresh @{}] (put counters session fresh) fresh)))
    (put c what (inc (get c what 0)))))

(defn counts
  "A session's transport counts (a struct; {} before any request)."
  [session]
  (table/to-struct (get counters session @{})))

(defn demoted?
  "Whether a session rides SSE after a websocket failure."
  [session]
  (truthy? (and session (demoted session))))

(defn demote
  "Pin a session to SSE after a websocket failure (`why`, its text)."
  [session why]
  (when session
    (put demoted session why)
    (count! session :websocket-failures)))

(defn transport-setting
  ```The transport a `transport` setting names: :sse, :websocket,
  :websocket-cached or :auto (the default, also for nil or an unknown
  value).```
  [setting]
  (case (if (keyword? setting) (string setting) setting)
    "sse" :sse
    "websocket" :websocket
    "web-socket" :websocket
    "websocket-cached" :websocket-cached
    :auto))

(defn- strip [body]
  (def t (merge body))
  (put t :input nil)
  (put t :previous_response_id nil)
  (table/to-struct t))

(defn input-delta
  ```The input items `body` adds to a continuation's baseline (the last
  request's input, then the items its reply added), or nil when the body
  differs in anything but its input or its input does not start with the
  baseline.```
  [body continuation]
  (when (deep= (strip body) (strip (continuation :body)))
    (def current (get body :input []))
    (def baseline [;(get-in continuation [:body :input] []) ;(continuation :items)])
    (when (and (>= (length current) (length baseline))
               (deep= (tuple/slice current 0 (length baseline)) (tuple/slice baseline)))
      (tuple/slice current (length baseline)))))

(defn cached-body
  ```The body to send on connection `connection-id`: the delta with
  `previous_response_id` when the continuation is anchored to that
  connection and the body continues it, else the whole body.```
  [continuation body connection-id]
  (def delta (when (and continuation (= (continuation :connection-id) connection-id)
                        (not (empty? (get continuation :response-id ""))))
               (input-delta body continuation)))
  (if delta
    (table/to-struct (merge body {:previous_response_id (continuation :response-id) :input delta}))
    body))

(defn- open-connection [url headers env]
  (def ws (try (websocket/connect url :headers headers
                                  :proxy (http/proxy-for env (http/parse-url (string "http" (string/slice url 2)))))
            ([err] (error {:transport (string err)}))))
  (++ next-id)
  @{:ws ws :id next-id :opened (os/clock :monotonic)})

(defn close-session
  "Close a session's cached connection (its session ended)."
  [session]
  (when-let [entry (sessions session)]
    (put sessions session nil)
    (websocket/close (entry :ws))))

(defn acquire
  ```The connection a request of `session` (nil for none) to `url` rides:
  the session's idle cached connection when it has one younger than
  `idle-ttl` since its last use, else a new one (cached for the session).
  Returns @{:ws :id :cached :reused}; raises {:transport text} when the
  connection cannot open.```
  [url headers session env]
  (if (nil? session)
    (merge (open-connection url headers env) {:cached false :reused false})
    (let [entry (sessions session)]
      (if (and entry (not (entry :busy)) (not (get-in entry [:ws :closed])) (= url (entry :url))
               (< (- (os/clock :monotonic) (entry :used)) idle-ttl))
        (do (put entry :busy true) (count! session :connections-reused)
          (merge entry {:reused true}))
        (do (when (and entry (not (entry :busy))) (close-session session))
          (def fresh (merge (open-connection url headers env) {:url url :busy true :cached true :reused false}))
          # A busy connection (a concurrent request) keeps its place; the new one is not cached.
          (unless (and entry (entry :busy)) (put sessions session fresh))
          (count! session :connections-created)
          (if (= fresh (sessions session)) fresh (merge fresh {:cached false})))))))

(defn take-continuation
  "Take the continuation anchored to a session's connection `connection-id`, if any."
  [session connection-id]
  (when-let [entry (sessions session)]
    (when (= (entry :id) connection-id)
      (def c (entry :continuation))
      (put entry :continuation nil)
      c)))

(defn release
  ```Give a request's connection back: a cached one kept (`keep`) stays for
  the session's next request with `continuation` ({:body :response-id
  :items :connection-id}, or nil); anything else is closed.```
  [connection keep continuation]
  (def entry (when (connection :cached) (find |(= ($ :id) (connection :id)) (values sessions))))
  (if (and entry keep (not (get-in entry [:ws :closed])))
    (do (put entry :busy false) (put entry :used (os/clock :monotonic)) (put entry :continuation continuation))
    (do (when entry (eachp [k v] sessions (when (= v entry) (put sessions k nil))))
      (websocket/close (connection :ws)))))

(defn send-request
  ```Send `body` as a `response.create` message, counting it for `session`
  as a delta or a full-context request.```
  [connection body session]
  (count! session :websocket-requests)
  (count! session (if (body :previous_response_id) :delta-requests :full-context-requests))
  (try (websocket/send-text (connection :ws) (json/encode-string (merge body {:type "response.create"})))
    ([err] (error {:transport (string err)}))))

(defn event-reader
  ```The request's events as a next-event function over the connection's
  messages ({:data text}, as an SSE event reads), nil once a message whose
  type is in `terminals` was read. A close, an end or a read failure before
  that raises {:transport text}; a binary message is not an event.```
  [connection terminals]
  (var done false)
  (fn []
    (unless done
      (def msg (try (websocket/receive (connection :ws)) ([err] (error {:transport (string err)}))))
      (case (get msg :type)
        nil (error {:transport "the connection ended before the response completed"})
        :close (error {:transport (string/format "the connection closed (%v)%s" (msg :code)
                                                 (if (empty? (msg :reason)) "" (string ": " (msg :reason))))})
        :binary (error {:transport "the server sent a binary message"})
        :text (let [decoded (try (json/decode (msg :data)) ([_] nil))]
                (when (index-of (get decoded :type) terminals) (set done true))
                {:data (msg :data)})))))

(defn visible-event?
  ```Whether a Responses event can carry output the user sees: lifecycle,
  telemetry and vendor metadata stay internal, so an attempt rejected after
  them can still be retried or fall back.```
  [event]
  (def t (get event :type))
  (and (string? t)
       (or (index-of t ["response.completed" "response.done" "response.incomplete"])
           (some |(string/has-prefix? $ t)
                 ["response.output_" "response.reasoning_" "response.content_" "response.refusal." "response.function_"]))))
