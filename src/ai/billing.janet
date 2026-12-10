# The billing-mode classifier (pa-ai `billing.rs`) and the session's stamp
# (pa-core `session_engine/billing.rs`): how one model call is paid for, from
# the serving endpoint, the credential's kind, the provider, and the call's
# recorded cost. Pure: the caller names the credential's kind, never the
# secret. A mode is the transcript's `usage.billing`, in the Rust wire form:
#   {:mode "pay_as_you_go" :source "catalog" | "provider_reported"}
#   {:mode "plan" :providerQuota bool}  {:mode "flat_rate"}  {:mode "free"}
#   {:mode "unknown"}
# A credential kind is :none, :oauth, :token-exchange, :metered-key, or
# :subscription-token-key (a Claude subscription token pasted as a key).

(import ../std/http :as http)

# Providers whose subscription sign-in is a plan, and whether the provider
# serves usage windows for it (the `/usage` quota cards).
(def- oauth-plan-providers {"anthropic" true "openai-codex" true "github-copilot" true "xai" false})

# Providers that sell plans on an API key, and whether they serve usage windows.
(def- plan-providers {"xiaomi-token-plan-cn" false "xiaomi-token-plan-ams" false "xiaomi-token-plan-sgp" false
                      "kimi-coding" false "opencode-go" false "synthetic" true})

# Providers that price every call themselves (OpenRouter's `usage.cost`).
(def- cost-reporting-providers ["openrouter"])

# Host suffixes that name a machine on the local network.
(def- local-name-suffixes [".local" ".lan" ".internal" ".home.arpa"])

(defn- ipv4 [host]
  (when-let [m (peg/match '(* (number (some (range "09"))) "." (number (some (range "09"))) "." (number (some (range "09"))) "." (number (some (range "09"))) -1) host)]
    (when (all |(<= 0 $ 255) m) m)))

(defn- private-host? [host]
  (def h (string/ascii-lower host))
  (if-let [octets (ipv4 h) [a b] octets]
    # Loopback, private, link-local and unspecified (0.0.0.0).
    (or (= a 127) (= a 10) (and (= a 172) (<= 16 b 31)) (and (= a 192) (= b 168))
        (and (= a 169) (= b 254)) (all zero? octets))
    (if (string/has-prefix? "[" h)
      (let [v6 (string/slice h 1 -2)
            head (scan-number (or (first (string/split ":" v6)) "") 16)]
        (or (= v6 "::1") (= v6 "::")
            # fc00::/7 unique-local and fe80::/10 link-local.
            (and head (= (band head 0xfe00) 0xfc00)) (and head (= (band head 0xffc0) 0xfe80))))
      (or (= h "localhost") (string/has-suffix? ".localhost" h)))))

(defn classify
  ```Classify one call. The rules apply in order:
  1. a loopback or private base URL, or a keyless provider on a local host name, is free;
  2. a subscription sign-in on anthropic, openai-codex, github-copilot or xai (or a Claude
     subscription token pasted as a key) is a plan;
  3. a provider compiled as a plan provider (or the zai coding endpoint) is a plan;
  4. a provider that prices calls itself (or a priced call without catalog rates) is
     pay-as-you-go, provider reported;
  5. a nonzero catalog rate is pay-as-you-go from the catalog;
  6. otherwise unknown: no price is known.
  `call` is {:provider :base-url :credential :catalog-cost [rates] :recorded-cost}.```
  [call]
  (def provider (string (call :provider)))
  (def host (let [[ok u] (protect (http/parse-url (or (call :base-url) "")))] (when ok (u :host))))
  (def keyless-local
    (and (= (call :credential) :none) host (not (string/has-prefix? "[" host)) (not (ipv4 host))
         (let [h (string/ascii-lower host)]
           (or (not (string/find "." h)) (some |(string/has-suffix? $ h) local-name-suffixes)))))
  (def signed-in-plan
    (case (call :credential)
      :oauth (get oauth-plan-providers provider)
      :subscription-token-key (when (= provider "anthropic") (get oauth-plan-providers provider))))
  (def catalog-priced (some |(not= 0 $) (call :catalog-cost)))
  (cond
    (or (and host (private-host? host)) keyless-local) {:mode "free"}
    (not (nil? signed-in-plan)) {:mode "plan" :providerQuota signed-in-plan}
    (has-key? plan-providers provider) {:mode "plan" :providerQuota (plan-providers provider)}
    (and (= provider "zai") (string/find "/api/coding/" (or (call :base-url) ""))) {:mode "plan" :providerQuota false}
    (or (index-of provider cost-reporting-providers) (and (not catalog-priced) (> (call :recorded-cost) 0)))
    {:mode "pay_as_you_go" :source "provider_reported"}
    catalog-priced {:mode "pay_as_you_go" :source "catalog"}
    {:mode "unknown"}))

(defn credential-kind
  ```The kind of a provider's credential as request auth resolves it: the
  stored sign-in (an auth.json entry, or nil) wins over the key the request
  is otherwise made with (`key`, an environment key, or nil).```
  [stored key]
  (defn shape [k] (if (string/has-prefix? "sk-ant-oat" k) :subscription-token-key :metered-key))
  (case (get stored "type")
    "oauth" :oauth
    "token_exchange" :token-exchange
    "api_key" (shape (or key (get stored "key") ""))
    (if key (shape key) :none)))

(defn stamp
  ```The billing mode of a call model `m` served at `base-url` with credential
  kind `credential`, its recorded cost `recorded-cost`.```
  [m base-url credential recorded-cost]
  (classify {:provider (m :provider) :base-url (or base-url (m :base-url)) :credential credential
             :catalog-cost (map |(get m $ 0) [:input-price :output-price :cache-read-price :cache-write-price])
             :recorded-cost recorded-cost}))
