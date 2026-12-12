# The prime-inference live model list (pa-models prime_inference.rs): the
# credentialed `/models` answer, parsed, built over the compiled
# prime-inference entries as templates, gated on covering half of them,
# cached on disk under its credential scope, and served in place of the
# compiled rows (models/set-prime-inference).
#
# `X-Prime-Team-ID` (when a team is configured) is what makes private
# models (internal/, dev/, or an id with a colon) appear for entitled
# users, so the snapshot belongs to one credential and team scope (an
# HMAC of the team over the key: stable for reuse, never the key) and is
# served for that scope only. A 401 or 403 drops the scope's snapshot; any
# other failure keeps the last good one. Refreshes are coalesced and, unless
# forced, at most hourly; nothing user-visible waits on one.

(import ../std/json :as json)
(import ../locked_file :as locked-file)
(import ../auth :as auth)
(import ./oauth :as oauth)
(import ./models :as models)
(import ./live-catalog :as live-catalog)

(def base-url "The prime-inference API." "https://api.pinference.ai/api/v1")
(def cache-file "The cache's file name in the agent dir." "prime-inference-models-cache.json")
(def- max-bytes (* 2 1024 1024))
(def- min-coverage 0.5)

(defn- now-ms [] (math/floor (* 1000 (os/time))))
(defn- present [v] (unless (= v :null) v))

(defn private-id?
  "Whether a prime-inference model id is a private route's."
  [id]
  (def lower (string/ascii-lower id))
  (truthy? (or (string/has-prefix? "internal/" lower) (string/has-prefix? "dev/" lower) (string/find ":" lower))))

(defn scope-key
  ```The cache scope of a key and team: HMAC-SHA256 of the team id, after a
  domain-separation prefix, keyed by the API key, in hex.```
  [api-key team-id]
  (string/join (map |(string/format "%02x" $)
                    (oauth/hmac-sha256 api-key (string "prime-agent:private-prime-authorization:v1\0" (or team-id ""))))))

(defn credentials
  ```The prime-inference credentials of a session scope and its auth file:
  {:api-key :team-id}, or nil without a key. The team is the scope's
  PRIME_TEAM_ID, else the stored sign-in's team (which rides with the
  stored key only).```
  [scope auth-path]
  (when-let [found (auth/api-key scope auth-path "prime-inference")]
    (def env-team (string/trim (or (get (scope :env) "PRIME_TEAM_ID") "")))
    (def team (if (empty? env-team)
                (when (= (found :type) "api_key")
                  (get-in (auth/load auth-path) ["prime-inference" "primeTeam" "teamId"]))
                env-team))
    (table/to-struct @{:api-key (found :key) :team-id team})))

# ------------------------------------------------------------------
# Parsing and building

(defn- strings
  # A non-empty de-duplicated list of the non-empty strings in `v`, or nil.
  [v]
  (when (indexed? v)
    (def seen @{})
    (def out (seq [x :in v :when (and (string? x) (not (empty? x)) (not (seen x)))] (put seen x true) x))
    (unless (empty? out) out)))

(def- control-char ~(+ (range "\x00\x1f") "\x7f" (* "\xC2" (range "\x80\x9f"))))
(defn- price [v] (when (and (number? v) (>= v 0) (< v math/inf)) v))

(defn parse
  ```The `/models` payload (decoded with string keys) as entries; an entry
  without a usable id or price, or whose declared parameters lack tools,
  is dropped. Raises without a `data` array, on a duplicate id, or (unless
  `allow-empty`) when nothing is left.```
  [payload &opt allow-empty]
  (def items (when (dictionary? payload) (payload "data")))
  (unless (indexed? items) (error "Invalid Prime Inference model catalog"))
  (def seen @{})
  (def out @[])
  (each item items
    (def id (when (dictionary? item) (item "id")))
    (def pricing (when (dictionary? item) (present (item "pricing"))))
    (def specs (when (dictionary? item) (get item "specs" {})))
    (def input (when (dictionary? pricing) (price (pricing "input_usd_per_mtok"))))
    (def output (when (dictionary? pricing) (price (pricing "output_usd_per_mtok"))))
    (def parameters (when (dictionary? item) (strings (item "supported_parameters"))))
    (when (and (string? id) (<= 1 (length id) 1024) (not (peg/find control-char id)) (dictionary? specs) input output)
      (when (seen id) (errorf "Duplicate Prime Inference model %s" id))
      (put seen id true)
      (unless (and parameters (not (index-of "tools" parameters)))
        (def modalities (let [m (specs "modalities")] (if (dictionary? m) m {})))
        (def reasoning (present (item "reasoning")))
        (def name (when (string? (item "display_name"))
                    (string/trim (peg/replace-all control-char "" (item "display_name")))))
        (def entry @{:id id :input input :output output :supported-parameters parameters
                     :name (unless (empty? (or name "")) name)
                     :cache-read (price (get pricing "cache_read_usd_per_mtok"))
                     :cache-write (price (get pricing "cache_write_usd_per_mtok"))
                     :reasoning-efforts (when (dictionary? reasoning) (strings (reasoning "supported_efforts")))
                     :reasoning-mandatory (when (and (dictionary? reasoning) (= true (reasoning "mandatory"))) true)
                     :serving (let [s (item "serving")] (when (index-of s ["hosted" "gateway"]) s))})
        (when (and (int? (specs "context_window")) (int? (specs "max_output_tokens"))
                   (boolean? (specs "supports_reasoning"))
                   (not (empty? (or (strings (modalities "input")) []))) (not (empty? (or (strings (modalities "output")) []))))
          (def context (max 0 (specs "context_window")))
          (put entry :context context)
          (put entry :max-tokens (min (max 0 (specs "max_output_tokens")) context))
          (put entry :vision (truthy? (index-of "image" (modalities "input"))))
          (put entry :reasoning (specs "supports_reasoning")))
        (array/push out (table/to-struct entry)))))
  (when (and (empty? out) (not allow-empty)) (error "Prime Inference model catalog is empty"))
  out)

(defn controls
  ```The reasoning controls a route's declared parameters give:
  {:supports-effort :format :levels}, or nil when it declares none (the
  template's controls then stand). Only declared values are ever sent.```
  [entry]
  (when-let [supported (entry :supported-parameters)]
    (def effort (truthy? (index-of "reasoning_effort" supported)))
    (def toggle (truthy? (index-of "reasoning" supported)))
    (def mandatory (entry :reasoning-mandatory))
    (def levels
      (cond
        (and effort (entry :reasoning-efforts))
        (table/to-struct
          (merge @{:off (if mandatory :null "none")}
                 (tabseq [l :in ["minimal" "low" "medium" "high" "xhigh" "max"]]
                   (keyword l) (if (index-of l (entry :reasoning-efforts)) l :null))))
        toggle
        (table/to-struct (merge (if mandatory @{:off :null} @{})
                                {:minimal :null :low :null :medium :null :xhigh :null :max :null :high "high"}))))
    {:supports-effort effort
     :format (cond (index-of "enable_thinking" supported) "zai" (and toggle (not effort)) "openrouter")
     :levels levels}))

(def- default-compat
  {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false
   :maxTokensField "max_tokens" :supportsStrictMode false})

(defn build
  ```The live model list from `entries` over `templates` (the compiled
  prime-inference entries), or nil when it covers fewer than `minimum`
  templates (default half of them). Private routes are kept only with
  `include-private`; an entry without a template needs its full specs.```
  [templates entries include-private &opt minimum]
  (def by-id (tabseq [t :in templates] (string/ascii-lower (t :id)) t))
  (def out @[])
  (each e entries
    (def t (by-id (string/ascii-lower (e :id))))
    (when (and (or include-private (not (private-id? (e :id))))
               (or t (and (e :context) (e :max-tokens) (not (nil? (e :reasoning))))))
      (def context (or (e :context) (get t :context) 0))
      (def anthropic (string/has-prefix? "anthropic/" (string/ascii-lower (e :id))))
      (def compat (merge (or (get t :compat) default-compat) (if anthropic {:cacheControlFormat "anthropic"} {})))
      (def c (controls e))
      (when c
        (put compat :supportsReasoningEffort (c :supports-effort))
        (put compat :thinkingFormat (c :format)))
      (def levels (if c (c :levels) (get t :thinking-levels)))
      (def fallback-cache |(if t (get t $ 0) (if anthropic (* (e :input) (if (= $ :cache-read-price) 0.1 1.25)) 0)))
      (def vision (if (nil? (e :vision)) (truthy? (and t (index-of "image" (get t :input [])))) (e :vision)))
      (array/push out
                  (table/to-struct
                    (merge @{:id (e :id) :name (or (e :name) (get t :name) (e :id)) :api "openai-completions"
                             :provider :prime-inference :base-url base-url
                             :reasoning (if (nil? (e :reasoning)) (truthy? (get t :reasoning)) (e :reasoning))
                             :input (if vision ["text" "image"] ["text"])
                             :input-price (e :input) :output-price (e :output)
                             :cache-read-price (or (e :cache-read) (fallback-cache :cache-read-price))
                             :cache-write-price (or (e :cache-write) (fallback-cache :cache-write-price))
                             :context context :max-output (min (or (e :max-tokens) (get t :max-output) 0) context)
                             :compat (table/to-struct compat)}
                           (if levels {:thinking-levels levels} {})
                           (if (e :serving) {:serving (e :serving)} {}))))))
  (def floor (or minimum (math/ceil (* (length templates) min-coverage))))
  (when (>= (count |(by-id (string/ascii-lower ($ :id))) out) floor) out))

# ------------------------------------------------------------------
# The scoped cache and its refresh

(defn make
  ```The prime-inference list over the agent dir `dir` (the cache file's
  home; nil keeps none). Options: :url (the `/models` endpoint, default
  the API's), :fetcher (in place of live-catalog's `fetch`), :templates
  (default the compiled prime-inference entries), :interval-ms (how long
  a checked scope is not fetched again unforced, default the hour).```
  [dir &named url fetcher templates interval-ms]
  @{:url (or url (string base-url "/models")) :path (when dir (string dir "/" cache-file))
    :interval-ms (or interval-ms live-catalog/refresh-interval-ms)
    :fetch (or fetcher live-catalog/fetch)
    :templates (or templates (filter |(= ($ :provider) :prime-inference) models/compiled))
    :snapshot nil :loaded false :pending nil :attempts @{}})

(defn- served [pi payload]
  (build (pi :templates) (parse payload) true))

(defn- load-cache [pi]
  (unless (pi :loaded)
    (put pi :loaded true)
    (when-let [path (pi :path)]
      (def [ok snapshot]
        (protect
          (let [stored (json/decode (slurp path) :string)]
            (when (= (stored "url") (pi :url))
              {:scope (stored "scope") :fetched-at (stored "fetchedAt") :etag (stored "etag")
               :payload (stored "payload") :models (served pi (stored "payload"))}))))
      (when (and ok snapshot (snapshot :models)) (put pi :snapshot snapshot))))
  (pi :snapshot))

(defn stored-scope
  "The scope of the cached snapshot, or nil."
  [pi]
  (get (load-cache pi) :scope))

(defn- store [pi snapshot]
  (put pi :snapshot snapshot)
  (when-let [path (pi :path)]
    (if snapshot
      # Losing the cache costs a fetch at the next start, nothing more.
      (protect (locked-file/write-private
                 path (json/encode-string (table/to-struct
                                            (merge @{"url" (pi :url) "scope" (snapshot :scope)
                                                     "fetchedAt" (snapshot :fetched-at) "payload" (snapshot :payload)}
                                                   (if (snapshot :etag) {"etag" (snapshot :etag)} {}))))))
      (when (os/stat path) (os/rm path)))))

(defn- drive [pi creds scope env]
  (def previous (let [s (load-cache pi)] (when (= (get s :scope) scope) s)))
  (def headers (merge {"authorization" (string "Bearer " (creds :api-key))}
                      (if (creds :team-id) {"x-prime-team-id" (creds :team-id)} {})))
  (def [ok got] (protect ((pi :fetch) (pi :url) (get previous :etag) env :headers headers :limit max-bytes)))
  (cond
    (and (not ok) (peg/find ~(* "status " (+ "401" "403") -1) (string got)))
    (do (when previous (store pi nil)) nil)
    (not ok) (get previous :models)
    (got :not-modified)
    (when previous
      (store pi (merge previous {:fetched-at (now-ms)}))
      (previous :models))
    (let [[decoded payload] (protect (json/decode (got :body) :string))
          [built list] (if decoded (protect (served pi payload)) [false nil])]
      (if (and built list)
        (do (store pi {:scope scope :fetched-at (now-ms) :etag (got :etag) :payload payload :models list})
            list)
        (get previous :models)))))

(defn refresh
  ```Refresh the list for `creds` (see `credentials`; nil serves the compiled
  rows) and serve it (models/set-prime-inference); returns the models
  served, or nil for the compiled rows. Offline, the cache serves. Unless
  `force`, a scope checked within the hour (:interval-ms) is not fetched again. A refresh
  that starts while one runs waits for that one's answer.```
  [pi creds env &named force]
  (def scope (when creds (scope-key (creds :api-key) (creds :team-id))))
  (def cached (let [s (load-cache pi)] (when (and scope (= (get s :scope) scope)) (s :models))))
  (def result
    (cond
      (nil? creds) nil
      (live-catalog/offline? env) cached
      (pi :pending) (let [ch (ev/chan 1)] (array/push (pi :pending) ch) (ev/take ch))
      (and (not force)
           (when-let [at (or (get-in pi [:attempts scope]) (when cached (get-in pi [:snapshot :fetched-at])))]
             (<= 0 (- (now-ms) at) (dec (pi :interval-ms)))))
      cached
      (do
        (put-in pi [:attempts scope] (now-ms))
        (def waiters @[])
        (put pi :pending waiters)
        (def [ok list] (protect (drive pi creds scope env)))
        (put pi :pending nil)
        (each ch waiters (ev/give ch (when ok list)))
        (unless ok (error list))
        list)))
  (models/set-prime-inference result)
  result)
