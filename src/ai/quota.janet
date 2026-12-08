# Provider quota fetchers for the /usage page: each subscription provider's
# own usage endpoint, read with the stored credential and parsed into quota
# windows. Read-only: nothing here spends, resets, or refreshes anything.
# Every request has a bounded timeout, so callers run them off any paint
# path.
#
# A fetch returns {:plan plan-or-nil :windows [window ...]}, a window being
#   {:label s :used n :limit n-or-nil :unit :percent|:requests :resets-at-ms n-or-nil}
# (nil fields are absent). A failure raises the card's error text, never the
# URL or the body: the text is shown as-is.

(import ../std/http :as http)
(import ../std/json :as json)
(import ./oauth)
(import ./providers/anthropic)

(def request-timeout "Seconds before a hung endpoint fails its own card." 8)

(def anthropic-usage-base-url "https://api.anthropic.com")
(def openai-codex-usage-base-url "https://chatgpt.com/backend-api")
(def synthetic-quota-base-url "https://api.synthetic.new")

(def- unexpected "the usage endpoint returned an unexpected response")

(defn- get-json
  ```GET `url` with `headers` and parse the JSON body (string keys). A non-2xx
  status or an unparseable body raises the card's error text.```
  [url headers env]
  (def [ok res] (protect (http/request "GET" url {:headers headers :timeout request-timeout
                                                  :proxy (http/proxy-for env (http/parse-url url))})))
  (unless ok (errorf "request failed: %s" res))
  (def status (res :status))
  (cond
    (<= 200 status 299)
    (let [[ok v] (protect (json/decode (res :body) :string))]
      (if ok v (error unexpected)))
    (or (= status 401) (= status 403))
    (errorf "the provider rejected the sign-in (HTTP %d); run /login" status)
    (= status 429) (error "the usage endpoint is rate limited (HTTP 429)")
    (errorf "the usage endpoint answered HTTP %d" status)))

(defn- days-from-civil
  "Days since 1970-01-01 of a proleptic Gregorian date (Howard Hinnant's algorithm)."
  [year month day]
  (def years (if (<= month 2) (dec year) year))
  (def era (math/floor (/ years 400)))
  (def year-of-era (- years (* era 400)))
  (def day-of-year (+ (div (+ (* 153 (if (> month 2) (- month 3) (+ month 9))) 2) 5) day -1))
  (def day-of-era (+ (* year-of-era 365) (div year-of-era 4) (- (div year-of-era 100)) day-of-year))
  (+ (* era 146097) day-of-era -719468))

(def- iso-peg
  (peg/compile
    ~{:n (/ (<- (some (range "09"))) ,scan-number)
      :fraction (/ (<- (some (range "09"))) ,|(scan-number (string/slice (string $ "00") 0 3)))
      :zone (+ (* (set "Zz") (constant 0))
               (/ (* (<- (set "+-")) (<- (2 (range "09"))) (? ":") (? (<- (2 (range "09")))))
                  ,(fn [sign h &opt m]
                     (* (if (= sign "-") -1 1) (+ (* 3600000 (scan-number h)) (* 60000 (scan-number (or m "0")))))))
               (constant 0))
      :time (* (set "T ") :n ":" :n
               (+ (* ":" :n (+ (* "." :fraction) (constant 0))) (* (constant 0) (constant 0)))
               :zone)
      :main (* :s* :n "-" :n "-" :n (? :time) :s* -1)}))

(defn parse-iso-ms
  ```An RFC 3339 / ISO-8601 timestamp (`2026-11-18T19:00:00.123+00:00`,
  `...Z`, or a bare `2026-12-01` date read as UTC midnight, the JavaScript
  Date.parse rule) in epoch ms, or nil.```
  [text]
  (when-let [[year month day hour minute second millis offset] (peg/match iso-peg text)]
    (when (and (<= 1 month 12) (<= 1 day 31))
      (+ (* 86400000 (days-from-civil year month day))
         (* 3600000 (or hour 0)) (* 60000 (or minute 0)) (* 1000 (or second 0)) (or millis 0)
         (- (or offset 0))))))

(defn- number
  "A finite JSON number, or a numeric string (which some endpoints send); nil otherwise."
  [v]
  (def n (cond (number? v) v (string? v) (scan-number (string/trim v))))
  (when (and n (not (nan? n)) (not= n math/inf) (not= n (- math/inf))) n))

(defn- clamp [x lo hi] (max lo (min hi x)))

(defn- percent-window
  "A percent window; nil without a utilization (a null or idle bucket)."
  [label used resets-at]
  (when used
    {:label label :used (clamp used 0 100) :limit 100 :unit :percent
     :resets-at-ms (when (string? resets-at) (parse-iso-ms resets-at))}))

(defn- non-empty-string [v] (when (and (string? v) (not (empty? v))) v))

(defn anthropic-quota
  ```The Claude subscription windows: `GET {base}/api/oauth/usage` with the
  OAuth access token. Reads `five_hour` / `seven_day` / `seven_day_opus` /
  `seven_day_sonnet` as {utilization 0..100, resets_at} (null: the window is
  not running) and the `limits[]` rows of kind weekly_scoped for the
  model-scoped weekly caps.```
  [base-url access-token &named env]
  (def payload (get-json (string (string/trimr base-url "/") "/api/oauth/usage")
                         {"Authorization" (string "Bearer " access-token)
                          "anthropic-beta" "oauth-2025-04-20"
                          "Accept" "application/json"
                          "User-Agent" (string "claude-cli/" anthropic/claude-code-version)}
                         env))
  (unless (dictionary? payload) (error unexpected))
  (def windows
    (seq [[field label] :in [["five_hour" "5-hour"] ["seven_day" "Weekly"]
                             ["seven_day_opus" "Weekly (Opus)"] ["seven_day_sonnet" "Weekly (Sonnet)"]]
          :let [bucket (payload field)
                w (when (dictionary? bucket) (percent-window label (number (bucket "utilization")) (bucket "resets_at")))]
          :when w]
      w))
  (each row (if (indexed? (payload "limits")) (payload "limits") [])
    (when-let [_ (= "weekly_scoped" (get row "kind"))
               model (non-empty-string (string/trim (or (non-empty-string (get-in row ["scope" "model" "display_name"])) "")))
               label (string "Weekly (" model ")")
               _ (not (some |(= label ($ :label)) windows))
               w (percent-window label (number (row "percent")) (row "resets_at"))]
      (array/push windows w)))
  {:windows (tuple/slice windows)})

(defn- window-label
  "`5-hour`, `Daily`, `Weekly`, or `N-hour` / `N-day` for a window length in seconds."
  [seconds]
  (def hours (max 1 (math/round (/ seconds 3600))))
  (cond
    (= hours 24) "Daily"
    (= hours 168) "Weekly"
    (zero? (% hours 24)) (string (div hours 24) "-day")
    (string hours "-hour")))

(defn openai-codex-quota
  ```The ChatGPT (Codex) plan windows: `GET {base}/wham/usage` with the Codex
  OAuth bearer and the ChatGPT-Account-Id header, the account id read from
  the token's own claim. Reads `plan_type` and
  `rate_limit.{primary,secondary}_window` as {used_percent,
  limit_window_seconds, reset_after_seconds, reset_at}; `reset_at` is epoch
  seconds (past 10^12 already ms), else the reset is now + reset_after_seconds.
  The window names derive from limit_window_seconds.```
  [base-url access-token now-ms &named env]
  (def parts (string/split "." access-token))
  (def claims (when (= 3 (length parts))
                (when-let [raw (oauth/base64url-decode (parts 1))]
                  (def [ok v] (protect (json/decode raw :string)))
                  (when ok v))))
  (def account-id (when (dictionary? claims) (get-in claims ["https://api.openai.com/auth" "chatgpt_account_id"])))
  (unless (string? account-id) (error "the stored ChatGPT sign-in has no account id; run /login"))
  (def payload (get-json (string (string/trimr base-url "/") "/wham/usage")
                         {"Authorization" (string "Bearer " access-token)
                          "ChatGPT-Account-Id" account-id
                          "Accept" "application/json"}
                         env))
  (unless (dictionary? payload) (error unexpected))
  (def windows
    (seq [[field fallback] :in [["primary_window" "Primary"] ["secondary_window" "Secondary"]]
          :let [w (get-in payload ["rate_limit" field])
                used (when (dictionary? w) (number (w "used_percent")))]
          :when used]
      (def seconds (number (w "limit_window_seconds")))
      (def reset-at (number (w "reset_at")))
      (def after (number (w "reset_after_seconds")))
      {:label (if seconds (window-label seconds) fallback)
       :used (clamp used 0 100) :limit 100 :unit :percent
       :resets-at-ms (cond
                       reset-at (math/trunc (if (> reset-at 1e12) reset-at (* reset-at 1000)))
                       after (+ now-ms (math/trunc (* after 1000))))}))
  {:plan (non-empty-string (payload "plan_type")) :windows (tuple/slice windows)})

(defn github-api-base-url
  ```The GitHub REST origin for a Copilot sign-in: https://api.github.com, or
  https://api.<domain> for a GitHub Enterprise domain.```
  [&opt enterprise-domain]
  (def domain (when enterprise-domain (string/trim enterprise-domain)))
  (if (or (nil? domain) (empty? domain))
    "https://api.github.com"
    (let [host (string/trimr (reduce |(if (string/has-prefix? $1 $0) (string/slice $0 (length $1)) $0)
                                     domain ["https://" "http://"]) "/")]
      (string "https://api." (if (string/has-prefix? "api." host) (string/slice host 4) host)))))

(def copilot-client-headers
  "The headers GitHub's Copilot routes expect of a Copilot client."
  {"User-Agent" "GitHubCopilotChat/0.48.1" "Editor-Version" "vscode/1.136.1"
   "Editor-Plugin-Version" "copilot-chat/0.48.1" "Copilot-Integration-Id" "vscode-chat"})

(defn github-copilot-quota
  ```The Copilot quota snapshot: `GET {api}/copilot_internal/user` with the
  GitHub OAuth token (the stored credential's refresh token). Reads
  `copilot_plan`, `quota_reset_date`, and
  `quota_snapshots.{premium_interactions,chat,completions}` as {entitlement,
  remaining, unlimited}; used is entitlement - remaining. Unlimited chat and
  completions buckets are omitted; an unlimited premium bucket shows its use
  without a limit.```
  [api-base-url github-token &named env]
  (def payload (get-json (string (string/trimr api-base-url "/") "/copilot_internal/user")
                         (merge copilot-client-headers
                                {"Authorization" (string "Bearer " github-token) "Accept" "application/json"})
                         env))
  (def snapshots (when (dictionary? payload) (payload "quota_snapshots")))
  (unless snapshots (error unexpected))
  (def resets (when (string? (payload "quota_reset_date")) (parse-iso-ms (payload "quota_reset_date"))))
  (def windows
    (seq [[field label] :in [["premium_interactions" "Premium requests"] ["chat" "Chat"] ["completions" "Completions"]]
          :let [bucket (when (dictionary? snapshots) (snapshots field))
                unlimited (and (dictionary? bucket) (= true (bucket "unlimited")))
                entitlement (when (dictionary? bucket) (number (bucket "entitlement")))
                remaining (when (dictionary? bucket) (number (bucket "remaining")))]
          :when (and entitlement remaining (or (not unlimited) (= field "premium_interactions")))]
      {:label label :used (max 0 (- entitlement remaining)) :limit (unless unlimited entitlement)
       :unit :requests :resets-at-ms resets}))
  {:plan (non-empty-string (payload "copilot_plan")) :windows (tuple/slice windows)})

(defn synthetic-quota
  ```The Synthetic subscription window: `GET {base}/v2/quotas` with the API key
  as a bearer token (the call does not count against the subscription).
  Reads `subscription` as {limit, requests, renewsAt}; an account without a
  subscription reports no window.```
  [base-url api-key &named env]
  (def payload (get-json (string (string/trimr base-url "/") "/v2/quotas")
                         {"Authorization" (string "Bearer " api-key) "Accept" "application/json"}
                         env))
  (unless (dictionary? payload) (error unexpected))
  (def sub (payload "subscription"))
  (def used (when (dictionary? sub) (number (sub "requests"))))
  {:windows (if used
              [{:label "Subscription" :used (max 0 used) :limit (number (sub "limit")) :unit :requests
                :resets-at-ms (when (string? (sub "renewsAt")) (parse-iso-ms (sub "renewsAt")))}]
              [])})
