# Provider quota fetchers, ported from crates/pa-ai/src/quota/tests.rs: each
# fetcher against a loopback server serving its endpoint's recorded shape.
(use ./harness)
(import ../src/ai/quota :as quota)
(import ../src/ai/oauth :as oauth)
(import ../src/std/http :as http)
(import ../src/std/json :as json)

(defn fixture [name] (slurp (string (os/cwd) "/test/fixtures/quota/" name)))

(defn serve-once
  "A loopback server answering with `status` and `body`; returns [server base seen-requests]."
  [status body]
  (def seen @[])
  (def server (http/serve "127.0.0.1" 0 (fn [req] (array/push seen req)
                                           {:status status :headers {"content-type" "application/json"} :body body})))
  [server (string "http://127.0.0.1:" (in (net/localname server) 1)) seen])

(defn fetched-with [fixture-name f]
  (def [server base seen] (serve-once 200 (fixture fixture-name)))
  (defer (:close server)
    (def result (f base))
    (def req (first seen))
    [result (string/ascii-lower (req :method)) (req :target) (req :headers)]))

(deftest anthropic-usage-parses-the-fixed-and-model-scoped-windows
  (def [r method target headers] (fetched-with "anthropic_usage.json" |(quota/anthropic-quota $ "oat-token")))
  (is= {:windows [{:label "5-hour" :used 37 :limit 100 :unit :percent :resets-at-ms 1795028400402}
                  {:label "Weekly" :used 62 :limit 100 :unit :percent :resets-at-ms 1795244400402}
                  {:label "Weekly (Opus)" :used 12 :limit 100 :unit :percent :resets-at-ms 1795244400000}]}
       r)
  (is= ["get" "/api/oauth/usage" "Bearer oat-token" "oauth-2025-04-20"]
       [method target (headers "authorization") (headers "anthropic-beta")]))

(deftest codex-usage-parses-both-windows-and-resolves-relative-resets
  (def token (string "h." (oauth/base64url (json/encode-string {"https://api.openai.com/auth" {:chatgpt_account_id "acct-123"}})) ".s"))
  (def now-ms 1795003200000)
  (def [r method target headers] (fetched-with "openai_codex_usage.json" |(quota/openai-codex-quota $ token now-ms)))
  (is= {:plan "plus"
        :windows [{:label "5-hour" :used 41 :limit 100 :unit :percent :resets-at-ms 1795008600000}
                  {:label "Weekly" :used 9 :limit 100 :unit :percent :resets-at-ms (+ now-ms 400000000)}]}
       r)
  (is= ["get" "/wham/usage" "acct-123"] [method target (headers "chatgpt-account-id")])
  (is= "the stored ChatGPT sign-in has no account id; run /login"
       (string (last (protect (quota/openai-codex-quota "http://127.0.0.1:9" "not-a-jwt" now-ms))))))

(deftest copilot-usage-reads-the-premium-bucket-and-skips-unlimited-ones
  (def [r method target headers] (fetched-with "github_copilot_user.json" |(quota/github-copilot-quota $ "gho_token")))
  (is= {:plan "individual"
        :windows [{:label "Premium requests" :used 88 :limit 300 :unit :requests :resets-at-ms 1796083200000}]}
       r)
  (is= ["get" "/copilot_internal/user" "Bearer gho_token"] [method target (headers "authorization")]))

(deftest synthetic-quotas-read-the-subscription-window
  (def [r method target headers] (fetched-with "synthetic_quotas.json" |(quota/synthetic-quota $ "syn_key")))
  (is= {:windows [{:label "Subscription" :used 42 :limit 135 :unit :requests :resets-at-ms 1795028400402}]} r)
  (is= ["get" "/v2/quotas" "Bearer syn_key"] [method target (headers "authorization")]))

(deftest a-rejected-sign-in-is-the-cards-error
  # Never the URL or the body.
  (def [server base _] (serve-once 401 `{"error":"secret detail"}`))
  (defer (:close server)
    (is= "the provider rejected the sign-in (HTTP 401); run /login"
         (string (last (protect (quota/anthropic-quota base "expired")))))))

(deftest iso-timestamps-parse-offsets-fractions-and-bare-dates
  (is= [1795028400402 1795028400000 1795028400000 1796083200000 nil]
       (tuple/slice (map quota/parse-iso-ms ["2026-11-18T19:00:00.402373+00:00" "2026-11-18T21:30:00+02:30"
                                             "2026-11-18T19:00:00Z" "2026-12-01" "soon"]))))

(deftest enterprise-copilot-sign-ins-use-their-own-api-origin
  (is= ["https://api.github.com" "https://api.company.ghe.com"]
       [(quota/github-api-base-url) (quota/github-api-base-url "https://company.ghe.com/")]))

(report)
