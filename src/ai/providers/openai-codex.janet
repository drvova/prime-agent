# OpenAI Codex Responses (`openai-codex-responses`): the ChatGPT backend's
# Codex endpoint, signed in with a ChatGPT subscription (src/ai/oauth-codex.janet),
# over SSE (pa-ai openai_codex_responses). The request is a Responses
# request with the system prompt as `instructions`; the stream is a
# Responses stream whose terminal and error events the endpoint words its
# own way (`map-event`). The account id the token carries goes in a header.
#
# Unless the request's :transport is :sse, a turn rides the websocket mode
# first (src/ai/responses-websocket.janet): the session's connection, its
# follow-up requests sent as the delta after `previous_response_id`. A
# stale continuation (`previous_response_not_found` before any output) is
# sent again once, whole, on a fresh connection; a transport failure
# pins the session to SSE, and falls back to SSE for the turn when it came
# before any output (one after output is the turn's error).

(import ../turn :as turn)
(import ./openai-responses :as responses)
(import ../responses-websocket :as ws)
(import ../../std/json :as json)
(import ../oauth :as oauth)

(def default-base-url "The ChatGPT backend." "https://chatgpt.com/backend-api")
(def- jwt-claim-path "https://api.openai.com/auth")

(defn resolve-url
  "The Codex responses endpoint for a base URL (empty for the default)."
  [base]
  (def raw (let [b (string/trim (or base ""))] (if (empty? b) default-base-url b)))
  (def normalized (string/trimr raw "/"))
  (cond
    (string/has-suffix? "/codex/responses" normalized) normalized
    (string/has-suffix? "/codex" normalized) (string normalized "/responses")
    (string normalized "/codex/responses")))

(defn account-id
  ```The ChatGPT account id a Codex access token (a JWT) carries; raises
  "Invalid token" or "No account ID in token".```
  [token]
  (def parts (string/split "." token))
  (unless (= 3 (length parts)) (error "Invalid token"))
  (def payload (oauth/base64url-decode (parts 1)))
  (def claims (try (json/decode payload :string) ([_] (error "Invalid token"))))
  (def id (when (dictionary? claims) (get-in claims [jwt-claim-path "chatgpt_account_id"])))
  (unless (string? id) (error "No account ID in token"))
  id)

(defn- platform-user-agent []
  (string "pi (" (os/which) "; " (case (os/arch) :x64 "x86_64" :aarch64 "aarch64" (string (os/arch))) ")"))

(defn headers
  ```The SSE request's headers: the model's, then the caller's, then the
  endpoint's own (bearer token, account id, originator, beta flag), which
  win; a session id names the request.```
  [model request account token]
  (def session (request :session-id))
  (turn/merge-headers (get model :headers {}) (get request :headers {})
                      {"Authorization" (string "Bearer " token) "chatgpt-account-id" account
                       "originator" "pi" "User-Agent" (platform-user-agent)
                       "OpenAI-Beta" "responses=experimental"
                       "accept" "text/event-stream" "content-type" "application/json"
                       "session_id" session "x-client-request-id" session}))

(def websocket-beta "The websocket handshake's beta flag." "responses_websockets=2026-02-06")

(defn websocket-url
  "The Codex websocket endpoint for a base URL: the responses endpoint as ws:// or wss://."
  [base]
  (def url (resolve-url base))
  (cond (string/has-prefix? "https://" url) (string "wss://" (string/slice url 8))
        (string/has-prefix? "http://" url) (string "ws://" (string/slice url 7))
        url))

(defn websocket-headers
  ```The websocket handshake's headers: the model's, the caller's, then the
  endpoint's own with the websocket beta flag; `request-id` (the session's
  id, or a fresh one) names the connection.```
  [model request account token request-id]
  (turn/merge-headers (get model :headers {}) (get request :headers {})
                      {"Authorization" (string "Bearer " token) "chatgpt-account-id" account
                       "originator" "pi" "User-Agent" (platform-user-agent)
                       "OpenAI-Beta" websocket-beta
                       "x-client-request-id" request-id "session_id" request-id}))

(defn build-body
  "The request body for one turn."
  [model request]
  (def level (turn/clamp-thinking model (request :thinking)))
  (table/to-struct
    (merge @{:model (model :id) :store false :stream true
             :instructions (or (request :system) "You are a helpful assistant.")
             :input (responses/convert-messages nil (request :messages) model false)
             :text {:verbosity "low"} :include ["reasoning.encrypted_content"]
             :tool_choice "auto" :parallel_tool_calls true :tools responses/tools}
           (if-let [id (request :session-id)] {:prompt_cache_key id} {})
           (if-let [t (request :temperature)] {:temperature t} {})
           (if-let [tier (request :service-tier)] {:service_tier (string tier)} {})
           (if (= level :off) {}
             {:reasoning {:effort (turn/thinking-name model level) :summary "auto"}}))))

(defn- usage-limit-message
  # The friendly text of a usage-limit error (a usage or rate-limit code, or
  # a 429), or nil.
  [err status]
  (def code (string (or (turn/present (get err :code)) (turn/present (get err :type)) "")))
  (when (or (string/find "usage_limit_reached" code) (string/find "usage_not_included" code)
            (string/find "rate_limit_exceeded" code) (= status 429))
    (def plan (if-let [p (turn/present (get err :plan_type))] (string " (" p " plan)") ""))
    (def when-text (if-let [at (turn/present (get err :resets_at))]
                     (string " Try again in ~"
                             (math/round (/ (max 0 (- (* 1000 at) (* 1000 (os/time)))) 60000)) " min.")
                     ""))
    (string/trim (string "You have hit your ChatGPT usage limit" plan "." when-text))))

(defn error-text
  ```The text of a failed answer: a usage limit's friendly text, else the
  error object's message, else the body (or "Request failed" for none).```
  [status _headers body]
  (def parsed (try (json/decode body) ([_] nil)))
  (def err (when (dictionary? parsed) (turn/present (parsed :error))))
  (cond
    (dictionary? err) (or (usage-limit-message err status) (turn/present (err :message)) body)
    (empty? body) "Request failed"
    body))

(def- statuses ["completed" "incomplete" "failed" "cancelled" "queued" "in_progress"])

(defn map-event
  ```A Codex stream event as the Responses parser reads it: `error` and
  `response.failed` raise (a nested error's usage limit in friendly text),
  and `response.done`/`completed`/`incomplete` become `response.completed`
  with the status normalized (an unknown one to null).```
  [event]
  (case (event :type)
    "error"
    (let [nested (let [e (event :error)] (when (dictionary? e) e))
          code (or (turn/present (event :code)) (when nested (or (turn/present (nested :code)) (turn/present (nested :type)))))
          message (or (turn/present (event :message)) (when nested (turn/present (nested :message))))
          friendly (when nested (usage-limit-message nested (turn/present (event :status_code))))]
      (errorf "provider: %s" (or friendly (string "Codex error: " (or message code (json/encode-string event))))))
    "response.failed"
    (errorf "provider: %s" (or (turn/present (get-in event [:response :error :message])) "Codex response failed"))
    "response.done" (map-event (merge event {:type "response.completed"}))
    "response.incomplete" (map-event (merge event {:type "response.completed"}))
    "response.completed"
    (let [r (turn/present (event :response))]
      (if (and (dictionary? r) (not (nil? (r :status))))
        (merge event {:response (merge r {:status (if (index-of (r :status) statuses) (r :status) :null)})})
        event))
    event))

(defn tier-multiplier
  "The cost multiplier of a service tier on a model (OpenAI's pricing page)."
  [model-id tier]
  (case tier
    "flex" 0.5
    "priority" (if (string/has-prefix? "gpt-5.5" model-id) 2.5 2)
    1))

(defn resolve-tier
  ```The tier a turn was billed at: the requested flex or priority tier when
  the response says "default", else the response's, else the request's.```
  [response-tier request-tier]
  (if (and (= response-tier "default") (index-of request-tier ["flex" "priority"]))
    request-tier
    (or response-tier request-tier)))

(def- terminal-events ["response.completed" "response.done" "response.incomplete"])

(defn- stale-continuation?
  # A websocket error event rejecting the request's previous_response_id.
  [event]
  (and (= (event :type) "error")
       (= "previous_response_not_found"
          (string/ascii-lower (string (or (turn/present (event :code))
                                          (when (dictionary? (event :error)) (turn/present (get-in event [:error :code])))
                                          ""))))))

(defn- over-websocket
  # The turn over the websocket mode, or nil when it falls back to SSE;
  # `on-tier` hears the service tier the response reports.
  [target request body account on-event on-tier]
  (def model (target :model))
  (def session (request :session-id))
  (def request-id (or session (string "codex_" (math/floor (* 1000 (os/clock :realtime))) "_"
                                      (string/join (map |(string/format "%02x" $) (os/cryptorand 4))))))
  (def profile {:url (websocket-url (target :base))
                :headers (websocket-headers model request account (target :key) request-id)
                :terminals terminal-events :chain-reset? stale-continuation?
                :map-event (fn [event]
                             (def mapped (map-event event))
                             (when-let [t (turn/present (get-in mapped [:response :service_tier]))] (on-tier t))
                             mapped)})
  (def attempt @{:started false :allow-reset true})
  (var outcome nil)
  (var retried false)
  (while (nil? outcome)
    (def [ok v] (protect (responses/websocket-attempt target request body attempt on-event profile)))
    (cond
      ok (set outcome v)
      (and (= v :chain-reset) (not retried))
      (do (set retried true) (ws/count! session :stale-continuation-retries))
      (= v :chain-reset) (error "provider: Codex error: previous_response_not_found")
      # Any transport failure pins the session to SSE (pa-ai record_failure);
      # one after output is still the turn's error.
      (and (dictionary? v) (v :transport))
      (do (ws/demote session (v :transport))
        (when (attempt :started) (errorf "provider: the Codex websocket failed: %s" (v :transport)))
        (ws/count! session :sse-fallbacks)
        (set outcome :fallback))
      (error v)))
  (unless (= outcome :fallback) outcome))

(defn stream-turn
  ```Run one turn against the Codex endpoint: over the websocket mode unless
  the request's :transport is :sse or its session was pinned to SSE, else
  (or after a fallback) over SSE.```
  [target request on-event]
  (def model (target :model))
  (def token (target :key))
  (def account (try (account-id token)
                 ([err] (errorf "provider: Failed to extract accountId from token: %s" err))))
  (def body (build-body model request))
  (def session (request :session-id))
  (def websocket (and (not= (request :transport) :sse) (not (ws/demoted? session))))
  (when (and (not= (request :transport) :sse) (not websocket)) (ws/count! session :sse-fallbacks))
  (var response-tier nil)
  (def r
    (or (when websocket
          (when-let [hook (request :on-payload)] (hook body))
          (over-websocket target request body account on-event |(set response-tier $)))
        (turn/stream (merge target {:base (resolve-url (target :base))}) ""
                     (headers model request account token) body request on-event
                     |(responses/parse-stream $0 model $1
                                              (fn [event]
                                                (def mapped (map-event event))
                                                (when-let [t (turn/present (get-in mapped [:response :service_tier]))]
                                                  (set response-tier t))
                                                mapped))
                     :error-text error-text)))
  (def m (tier-multiplier (model :id) (resolve-tier response-tier (when-let [t (request :service-tier)] (string t)))))
  (if (= m 1)
    r
    (let [c (r :cost)
          scaled (struct ;(mapcat |[$ (* m (c $))] [:input :output :cache-read :cache-write]))]
      (table/to-struct (merge r {:cost (table/to-struct (merge scaled {:total (+ ;(values scaled))}))})))))
