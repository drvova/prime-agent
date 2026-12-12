# OpenCode's routing identity on every transport (pa-ai
# tests/opencode_session.rs): each request to a loopback server is
# captured and answered 400, and its headers are read back.
(use ./harness)
(import ./provider_fixtures :as fx)
(import ../src/ai/providers :as providers)
(import ../src/ai/models :as models)

(def apis ["openai-completions" "openai-responses" "anthropic-messages" "google-generative-ai"])

(var captures 0)

(defn capture
  "The headers of the POST a `provider` model on `api` sends for session `id`, with the caller's `headers`."
  [api provider id &opt headers]
  (def [server seen base] (fx/sse-server "{}" 400 {"Content-Type" "application/json"}))
  (defer (:close server)
    (++ captures)
    (def m (models/register {:id (string "opencode-test-" captures) :provider provider :api api
                             :base-url base :reasoning false :input ["text"] :context 10000 :max-output 100
                             :input-price 0 :output-price 0}))
    (try (providers/stream-turn {:model (models/find-model (m :id)) :key "synthetic-only" :base base :env {}}
                                {:session-id id :cache-retention :none :transport :sse :headers headers
                                 :messages [{:role :user :text "x"}]})
         ([_] nil)) # the 400 is the turn's error; only the request is read
    ((find |(= "POST" ($ :method)) seen) :headers)))

(defn identity-headers [headers] [(headers "x-opencode-session") (headers "user-agent")])

(deftest opencode-session-identity-reaches-every-transport-without-cache-retention
  (is= (map (fn [_] ["conversation" "prime-agent"]) apis)
       (map |(identity-headers (capture $ :opencode-go "conversation")) apis)))

(deftest opencode-session-preserves-case-insensitive-explicit-overrides
  (def explicit {"X-OpenCode-Session" "explicit" "User-Agent" "custom-client"})
  (is= (map (fn [_] ["explicit" "custom-client"]) apis)
       (map |(identity-headers (capture $ :opencode-go "conversation" explicit)) apis)))

(deftest unrelated-gateway-does-not-receive-opencode-identity
  (is= nil ((capture "openai-completions" :custom-gateway "conversation") "x-opencode-session")))

(report)
