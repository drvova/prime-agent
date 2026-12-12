# Background endpoint discovery (pa-ai responses_websocket discovery.rs):
# zero-cost probes that learn whether an endpoint serves the Responses API
# over HTTP and its websocket mode, so `auto` can use them without a user
# setting. A probe never generates (no billed request):
#
# - The Responses route: `POST {base}/responses` with an empty `{}` body. A
#   validation answer (400 or 422 with a JSON error body) means the route
#   exists; 404 or 405 that it does not; anything else (401/403/429/5xx, a
#   non-JSON 400, a network failure) is inconclusive and records nothing.
# - The websocket mode: the handshake on `wss://{base}/responses`, one
#   `response.create` with `generate: false` (the documented warmup), then
#   close. Any Responses event means the mode answers; a refused upgrade
#   that it does not; a timeout is inconclusive.
#
# Discovery runs on a fiber its caller never awaits, one endpoint at a
# time with a pause between probes; it skips the verified endpoints and
# those checked within the learned record's TTL, and sends nothing offline
# (`PI_OFFLINE`). What it learns lives in ai/responses-websocket's learned
# records (the agent dir's responses-transport.json). A built-in Chat
# Completions model on an endpoint known to serve the route moves to the
# Responses wire (`upgrade-wire`), and a real request answered 404/405 there
# demotes the endpoint again (`demote-route`).

(import ./responses-websocket :as ws)
(import ../std/http :as http)
(import ../std/json :as json)
(import ../std/websocket :as websocket)
(import ./live-catalog :as live-catalog)

(def probe-timeout "Seconds each probe step (connect, answer) may take." 5)
(def probe-spacing "Seconds between two endpoints' probes (discovery never bursts)." 0.5)

(def- count-names [:probes :found-responses :found-websocket :upgrades :demotions])
(def- counts (tabseq [k :in count-names] k 0))
(def- upgraded "endpoint keys whose built-in models moved to the Responses wire" @{})

(defn take-counts
  ```The discovery counts since the last take, reset (the `agent endpoint
  discovery` event's): probes sent, probes that found the Responses route or
  its websocket mode, endpoints moved to the Responses wire, and moved
  endpoints demoted.```
  []
  (def taken (table/to-struct counts))
  (each k count-names (put counts k 0))
  taken)

(defn classify-route-answer
  ```What the answer to `POST {base}/responses` with an empty body says:
  :supported, :unsupported or :inconclusive.```
  [status body]
  (case status
    404 :unsupported
    405 :unsupported
    400 (if (let [v (try (json/decode body) ([_] nil))]
              (and (dictionary? v) (or (dictionary? (v :error)) (not (nil? (v :detail))))))
          :supported :inconclusive)
    422 (classify-route-answer 400 body)
    :inconclusive))

(defn discover-endpoint
  ```Probe one endpoint and record what it found. `target` is {:base-url
  :model-id (a model it serves, which the warmup names) :wire (:responses or
  :chat-completions, the wire it is reached over today) :headers (its
  requests' credentials)}; `env` chooses the proxy. A Chat Completions
  endpoint's route is probed first, and its websocket mode only when the
  route exists; a Responses endpoint's route is its own wire, so only its
  websocket mode is probed and recorded.```
  [target env]
  (def base (string/trimr (target :base-url) "/"))
  (def url (string base "/responses"))
  (def proxy (http/proxy-for env (http/parse-url url)))
  (def route
    (if (= (target :wire) :responses)
      :supported
      (do (++ (counts :probes))
        (def answer (try (http/request "POST" url {:headers (merge (target :headers) {"Content-Type" "application/json"})
                                                   :body "{}" :proxy proxy :timeout probe-timeout})
                      ([_] nil)))
        (if answer (classify-route-answer (answer :status) (string (answer :body))) :inconclusive))))
  (when (and (= route :supported) (= (target :wire) :chat-completions)) (++ (counts :found-responses)))
  (def socket
    (when (= route :supported)
      (++ (counts :probes))
      (def [connected conn] (protect (ev/with-deadline probe-timeout
                                       (websocket/connect (ws/websocket-url base) :headers (target :headers) :proxy proxy))))
      (cond
        # A refused or failed handshake; a timeout stays inconclusive.
        (not connected) (if (string/find "deadline expired" (string conn)) :inconclusive :unsupported)
        (defer (websocket/close conn)
          (def answered
            (try (ev/with-deadline probe-timeout
                   (websocket/send-text conn (json/encode-string {:type "response.create" :model (target :model-id)
                                                                  :input [] :store false :generate false}))
                   (websocket/receive conn))
              ([_] nil)))
          (def event (when (= (get answered :type) :text) (try (json/decode (answered :data)) ([_] nil))))
          (if (string? (get event :type)) :supported :inconclusive)))))
  (when (= socket :supported) (++ (counts :found-websocket)))
  (def found (merge (if (and (= (target :wire) :chat-completions) (not= route :inconclusive))
                      {:responses-http (= route :supported)} {})
                    (if (index-of socket [:supported :unsupported]) {:websocket (= socket :supported)} {})))
  (unless (empty? found) (ws/record-learned base (table/to-struct found))))

(defn discover-endpoints
  ```Check the endpoints `targets-of` names (called on discovery's own
  fiber, since resolving credentials may refresh a token: targets as
  `discover-endpoint` takes them) whose capabilities are unknown or stale,
  one at a time; returns at once with the fiber (nil offline:
  `live-catalog/offline?`). Endpoints are deduplicated by host, and a probe's
  failure is only its own.```
  [targets-of env]
  (unless (live-catalog/offline? env)
    (ev/go (fn []
             (def seen @{})
             (each target (targets-of)
               (def key (ws/endpoint-key (target :base-url)))
               (unless (or (nil? key) (seen key) (ws/verified? (target :base-url))
                           (ws/learned-endpoint (target :base-url)))
                 (put seen key true)
                 (protect (discover-endpoint target env))
                 (ev/sleep probe-spacing))))
           nil (ev/chan 1))))

(defn upgrade-wire
  ```The model on the Responses wire when it is a plain built-in Chat
  Completions model (no compat quirk, which the Responses path cannot
  carry, and not xAI, whose wire follows its credential) whose endpoint
  `base` is known to serve the Responses route (verified or discovered);
  else `model` as it is. A session decides this once, so a running session
  never switches wires.```
  [model base]
  (if (and (= (model :api) "openai-completions") (nil? (model :compat)) (not= (model :provider) :xai)
           (or (ws/verified? base) (= true (get (ws/learned-endpoint base) :responses-http))))
    (do (when-let [key (ws/endpoint-key base)]
          (unless (upgraded key) (put upgraded key true) (++ (counts :upgrades))))
      (table/to-struct (merge model {:api "openai-responses"})))
    model))

(defn demote-route
  ```An endpoint learned to serve the Responses route answered a real
  request 404/405: record the route (and its websocket mode) missing, so
  the next session keeps its models on Chat Completions.```
  [base]
  (when (= true (get (ws/learned-endpoint base) :responses-http))
    (++ (counts :demotions))
    (ws/record-learned base {:responses-http false :websocket false})))
