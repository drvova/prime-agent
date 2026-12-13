# Event sources and subscriptions on the runtime's bus: `event-define`,
# `event-publish` and `event-list`.
#
# Ported from the event half of pa-core's capability reference
# (`prompts/capabilities/events.md`) and pa-runtime's sources. A source has a
# name and, for a bus source, a JSON object schema its payloads are checked
# against; it is owned by the session that defined it, the only one that
# publishes or removes it. A timer or a watch source publishes its own events
# (src/sources.janet) while the runtime runs. A subscription wakes its
# session with a turn for each matching event (a saved session that is not
# open is opened for it), so a session reacts instead of polling. Sources
# and subscriptions are kept in the agent store and their timers and watches
# start again with the next runtime. A session's own subscriptions never
# receive what it publishes itself.
#
# The kernel functions reach the registry through host calls; the runtime
# owns it (`make-registry`, `handle`); the schedule and heartbeat kinds are
# the daemon's scheduled jobs (src/runtime/schedules.janet).
#
# A webhook source (`:webhook {:path "/ci"}`) listens on loopback only, for
# POSTs carrying `Authorization: Bearer <token>` (its :token) and
# `X-Signature-256: sha256=<hex HMAC-SHA256 of the body>` (its
# :hmac-secret), every secret given checked. Given neither, a token is
# generated when it is defined and shown once, in the defining call's
# answer. The secrets are kept in the agent dir's auth.json as the entry
# `webhook:<name>`, {"type": "webhook_secret", "token", "hmacSecret"} as
# pa-runtime's sources/secrets.rs writes it (a shape no provider list
# reads); its record names its port, path, body limit, the secrets it checks
# (:auth) and that entry, never a secret, and removing the source deletes
# it. Started
# again it takes its own port when free and records a new one otherwise.
# Every event it publishes is untrusted: the turn it starts runs behind the
# trust gate, its prompt wrapped as an <untrusted-event>. A runtime that
# keeps nothing (a print run) refuses one.

(use ./dsl)
(import ./log :as log)
(import ./types :as types)
(import ./sources :as sources)
(import ./std/json :as json)
(import ./std/natives :as natives)
(import ./runtime/bus :as bus)
(import ./auth :as auth)

(def max-sources "Sources one session owns at most, of every kind." 32)
(def max-subscriptions "Subscriptions one session holds at most." 64)
(def max-schema-bytes "The largest schema, as JSON." (* 16 1024))
(def max-payload-bytes "The largest payload, as JSON." (* 8 1024))
(def max-prompt-chars "The longest subscription prompt." 4000)
(def webhook-body-limit "The largest body a webhook takes, in bytes." (* 256 1024))

(def- name-peg (peg/compile ~(* (range "az") (between 0 63 (+ (range "az" "09") (set "._-"))) -1)))

# ------------------------------------------------------------------
# Payload schemas: the JSON Schema subset a source declares

(defn- type-ok? [t v]
  (case t
    "object" (dictionary? v)
    "array" (indexed? v)
    "string" (or (string? v) (buffer? v))
    "integer" (int? v)
    "number" (number? v)
    "boolean" (boolean? v)
    "null" (or (nil? v) (= v :null))
    false))

(defn- field
  "A key of `d` read as given, as a keyword or as a string (the first that is set; false counts)."
  [d k]
  (when (dictionary? d)
    (var v nil)
    (each key [k (keyword k) (string k)] (when (nil? v) (set v (get d key))))
    v))

(defn check-schema
  "Raise naming the problem when `schema` is not an object schema this registry reads."
  [schema]
  (unless (and (dictionary? schema) (= (field schema :type) "object"))
    (error "the schema must be a JSON object schema: {:type \"object\" :properties {...}}"))
  (when (> (length (json/encode-string schema)) max-schema-bytes)
    (errorf "the schema is over %d bytes as JSON" max-schema-bytes))
  (defn walk [s at]
    (def t (field s :type))
    (when (and t (not (index-of t ["object" "array" "string" "integer" "number" "boolean" "null"])))
      (errorf "the schema's %s has an unknown type %j" at t))
    (eachp [k sub] (or (field s :properties) {}) (walk sub (string at "." k)))
    (when-let [items (field s :items)] (walk items (string at "[]"))))
  (walk schema "payload"))

(defn validate
  "The errors of `value` against `schema` (an empty array when it conforms)."
  [schema value &opt at errs]
  (def at (or at "payload"))
  (def errs (or errs @[]))
  (def t (field schema :type))
  (cond
    (and t (not (type-ok? t value))) (array/push errs (string at " must be " (if (index-of (t 0) (string/bytes "aeiou")) "an " "a ") t))
    (and (field schema :enum) (not (index-of value (field schema :enum))))
    (array/push errs (string at " must be one of " (json/encode-string (field schema :enum))))
    (dictionary? value)
    (let [props (or (field schema :properties) {})]
      (each r (or (field schema :required) [])
        (when (nil? (field value r)) (array/push errs (string at "." r " is required"))))
      (each [k v] (sort (pairs value))
        (def sub (field props k))
        (cond
          sub (validate sub v (string at "." k) errs)
          (= (field schema :additionalProperties) false) (array/push errs (string at "." k " is not allowed")))))
    (indexed? value)
    (when-let [items (field schema :items)]
      (eachp [i v] value (validate items v (string at "[" i "]") errs))))
  errs)

# ------------------------------------------------------------------
# The registry (the runtime side)

(defn make-registry
  ```The event registry over the agent `store` and the runtime's `bus`.
  `deliver` (fn [session-id text delivery-mode trust source]) starts a
  subscriber's turn and returns :gone when the session no longer exists
  (its subscription is then dropped); it is called on its own fiber, so a
  slow delivery never holds the publisher, and a failed one is published on
  source/<name>/error. Options: :dir, the agent dir whose auth.json keeps
  webhook tokens (without one, webhooks are refused).```
  [store bus deliver &named dir]
  @{:store store :bus bus :deliver deliver :running @{} :dir dir
    :sources (tabseq [k :in (log/keys-with-prefix store "events/source/")] (string/slice k 14) (log/get-key store k))
    :subs (tabseq [k :in (log/keys-with-prefix store "events/sub/")] (string/slice k 11) (log/get-key store k))})

(defn- save-sub [reg rec]
  (put (reg :subs) (rec :id) rec)
  (log/put-key (reg :store) (string "events/sub/" (rec :id)) rec))

(defn- now-ms [] (math/floor (* 1000 (os/clock :realtime))))

(defn- matches? [filter payload]
  (all (fn [[k v]] (deep= v (field payload k))) (pairs (or filter {}))))

(defn- fire
  ```Deliver an event of source `name` to each subscription that matches it,
  except those of `from` (the publishing session). Returns the event id and
  the subscriptions it goes to.```
  [reg name payload from &opt trust]
  (def id (types/new-id "event"))
  (when-let [b (reg :bus)]
    (bus/publish b (string "source/" name "/published") {:event-id id :source name :payload payload}))
  (def targets (filter |(and (= ($ :source) name) (not= ($ :session) from) (matches? ($ :filter) payload))
                       (values (reg :subs))))
  (def text-of
    |(string "[agent-message from event " name "] " id "\n" ($ :prompt) "\n" (json/encode-string payload)))
  (each sub targets
    (ev/go (fn []
             (def [ok r] (protect ((reg :deliver) (sub :session) (text-of sub) (sub :delivery-mode)
                                                  (or trust :owner) name)))
             (cond
               # A subscription whose session no longer exists is dropped.
               (= r :gone) (do (put (reg :subs) (sub :id) nil)
                             (log/delete-key (reg :store) (string "events/sub/" (sub :id))))
               ok (when-let [cur (get-in reg [:subs (sub :id)])]
                    (save-sub reg (table/to-struct (merge cur {:delivered-count (inc (cur :delivered-count))}))))
               (when-let [b (reg :bus)]
                 (bus/publish b (string "source/" name "/error")
                              {:event-id id :subscription (sub :id) :error (string r)}))))
           nil (ev/chan 1)))
  {:event-id id :matched (length targets)})

(defn- secret-entry [name] (string "webhook:" name))

(defn- webhook-payload
  "A webhook body as an event payload: its JSON object, else {:body text}."
  [body]
  (def text (string (or body "")))
  (def decoded (try (json/decode text) ([_] nil)))
  (if (dictionary? decoded) decoded {:body text}))

(defn- save-source [reg rec]
  (put (reg :sources) (rec :name) rec)
  (log/put-key (reg :store) (string "events/source/" (rec :name)) rec))

(defn- start-webhook
  ```Listen for a webhook source: on its recorded port when free, else on a
  new one, recorded. Returns its stop function.```
  [reg rec]
  (def hook (rec :webhook))
  (def entry (get (auth/load (auth/auth-path (reg :dir))) (secret-entry (rec :name)) {}))
  (def token (get entry "token"))
  (def hmac-secret (get entry "hmacSecret"))
  (unless (or token hmac-secret)
    (errorf "the webhook %s has no token or HMAC key in auth.json (define it again)" (rec :name)))
  (def emit |(fire reg (rec :name) (webhook-payload ($ :body)) nil :untrusted))
  (defn listen [port] (sources/start-webhook (rec :name) (hook :path) token emit :port port :body-limit (hook :body-limit)
                                             :hmac-secret hmac-secret))
  # Janet's listener sets SO_REUSEPORT, so a port another listener holds
  # would be shared: one that answers a connect is taken.
  (defn taken? [port] (try (do (:close (natives/connect "127.0.0.1" (string port))) true) ([_] false)))
  (def w (if-let [port (hook :port)]
           (if (taken? port) (listen 0) (try (listen port) ([_] (listen 0))))
           (listen 0)))
  (unless (= (w :port) (hook :port))
    (save-source reg (table/to-struct (merge rec {:webhook (merge hook {:port (w :port)
                                                                         :url (string "http://127.0.0.1:" (w :port) (hook :path))})}))))
  (w :stop))

(defn- start-source
  "Start a timer, watch or webhook source's own events (a bus source has none to start)."
  [reg rec]
  (def emit (fn [e]
              (def payload (case (e :kind)
                             :timer {:scheduled-for (e :scheduled-for) :fired-at (e :fired-at)}
                             :watch {:changed (e :changed) :removed (e :removed)}))
              # A timer's last fire is kept, so a restart catches up from it
              # instead of starting over (an `at` timer that fired stays done).
              (when-let [_ (= (e :kind) :timer) kept (get-in reg [:sources (rec :name)])]
                (save-source reg (table/to-struct (merge kept {:last-fired-ms (e :fired-at)}))))
              (fire reg (rec :name) payload nil)))
  (def stop
    (cond
      (rec :timer) (sources/start-timer (rec :name) (rec :schedule) emit :last-fired-ms (rec :last-fired-ms))
      (rec :watch) (sources/start-watch (rec :name) (rec :path) emit :interval (get-in rec [:watch :interval]))
      (rec :webhook) (when (reg :dir) (start-webhook reg rec))))
  (when stop (put (reg :running) (rec :name) stop)))

(defn- stop-source [reg name]
  (when-let [stop (get-in reg [:running name])] (stop) (put (reg :running) name nil)))

(defn start-all
  "Start the kept timer and watch sources (a runtime does this as it starts)."
  [reg]
  (each rec (values (reg :sources)) (start-source reg rec)))

(defn stop-all "Stop every running source." [reg]
  (each name (keys (reg :running)) (stop-source reg name)))

(defn- timer-schedule
  "The text a timer spec ({:every} {:cron} or {:at}) is kept as, once src/sources.janet accepts it."
  [t]
  (sources/timer-schedule t)
  (def [k v] (first (pairs (table/to-struct (put (merge t) :tz nil)))))
  (string k " " v))

(defn- define-source [reg sid scope p]
  (def name (p :name))
  (def old (get-in reg [:sources name]))
  (when (and old (not= (old :owner) sid)) (errorf "the source %s belongs to another session" name))
  (when (> (count truthy? [(p :timer) (p :watch) (p :webhook)]) 1) (error "give at most one of :timer, :watch and :webhook"))
  (when (and old (or (old :timer) (old :watch) (old :webhook) (p :timer) (p :watch) (p :webhook)))
    (errorf "the source %s is a %s: remove it first (:remove true) to define it again" name
            (cond (old :timer) "timer" (old :watch) "watch" (old :webhook) "webhook" "bus source")))
  (when (and (p :webhook) (nil? (reg :dir)))
    (error "a webhook needs the daemon: this run keeps nothing, so it cannot listen for one"))
  (unless old
    (when (>= (count |(= ($ :owner) sid) (values (reg :sources))) max-sources)
      (errorf "this session owns %d sources, the most it may" max-sources)))
  (def own-events (or (p :timer) (p :watch) (p :webhook)))
  (when (and own-events (p :schema)) (error "a timer, a watch or a webhook publishes its own payloads: give no :schema"))
  (unless own-events (check-schema (p :schema)))
  (def path (when-let [w (p :watch)]
              (unless (and (dictionary? w) (string? (w :path))) (error ":watch is {:path \"dir\"}"))
              (def full (types/scope-path scope (w :path)))
              (unless (os/stat full) (errorf ":watch path %s does not exist" (w :path)))
              full))
  (def w (p :webhook))
  (when w
    (unless (and (dictionary? w) (string? (w :path)) (string/has-prefix? "/" (w :path)))
      (error ":webhook is {:path \"/route\"}, a path starting with /"))
    (each k [:token :hmac-secret]
      (unless (or (nil? (w k)) (and (string? (w k)) (not (empty? (w k)))))
        (errorf ":webhook's :%s is a non-empty string" k))))
  # Without a token or an HMAC key a token is generated here, and shown
  # once, in this call's answer.
  (def generated (when (and w (nil? (w :token)) (nil? (w :hmac-secret)))
                   (string/join (map |(string/format "%02x" $) (os/cryptorand 24)))))
  (def token (when w (or (w :token) generated)))
  (def hook (when w
              {:path (w :path) :body-limit webhook-body-limit :secret (secret-entry name)
               :auth (filter truthy? [(when token "token") (when (w :hmac-secret) "hmac-secret")])}))
  (when w
    (auth/set-credential (auth/auth-path (reg :dir)) (secret-entry name)
                         {:type "webhook_secret" :token token :hmacSecret (w :hmac-secret)}))
  (def rec (table/to-struct
             @{:name name :description (or (p :description) (get old :description) "")
               :schema (p :schema) :owner sid :defined-at (get old :defined-at (now-ms))
               :published-count (get old :published-count 0)
               :timer (p :timer) :schedule (when (p :timer) (timer-schedule (p :timer)))
               :watch (p :watch) :path path :webhook hook}))
  (save-source reg rec)
  (start-source reg rec)
  (def started (get-in reg [:sources name]))
  (if generated (merge started {:token generated}) started))

(defn- define-subscription [reg sid p]
  (def src (or (get-in reg [:sources (p :name)]) (errorf "no source %s: define it first" (p :name))))
  (def prompt (or (p :prompt) (error "a subscription needs :prompt, what the turn it starts reads")))
  (when (> (length prompt) max-prompt-chars) (errorf ":prompt is over %d characters" max-prompt-chars))
  (def mode (or (p :delivery-mode) "follow_up"))
  (unless (index-of mode ["follow_up" "steer"]) (errorf ":delivery-mode is \"follow_up\" or \"steer\", got %j" mode))
  (when-let [f (p :filter)]
    (unless (dictionary? f) (error ":filter is a struct of payload keys and the values they must equal"))
    (def props (field (src :schema) :properties))
    (each k (keys f)
      (unless (and props (field props k)) (errorf ":filter names %v, which the source's schema does not declare" k))))
  (when (>= (count |(= ($ :session) sid) (values (reg :subs))) max-subscriptions)
    (errorf "this session holds %d subscriptions, the most it may" max-subscriptions))
  (def rec {:id (types/new-id "sub") :source (p :name) :filter (p :filter) :prompt prompt
            :delivery-mode mode :label (p :label) :session sid :created-at (now-ms) :delivered-count 0})
  (save-sub reg rec)
  rec)

(defn- remove-named [reg sid p]
  (if (= (p :kind) "subscription")
    (let [sub (or (get-in reg [:subs (p :name)])
                  (errorf "no subscription %s (give the id event-define returned)" (p :name)))]
      (unless (= (sub :session) sid) (errorf "the subscription %s belongs to another session" (p :name)))
      (put (reg :subs) (sub :id) nil)
      (log/delete-key (reg :store) (string "events/sub/" (sub :id)))
      {:removed (sub :id)})
    (let [src (or (get-in reg [:sources (p :name)]) (errorf "no source %s" (p :name)))]
      (unless (= (src :owner) sid) (errorf "the source %s belongs to another session" (p :name)))
      (stop-source reg (src :name))
      (when (src :webhook) (auth/remove-credential (auth/auth-path (reg :dir)) (secret-entry (src :name))))
      (put (reg :sources) (src :name) nil)
      (log/delete-key (reg :store) (string "events/source/" (src :name)))
      (def gone (filter |(= ($ :source) (src :name)) (values (reg :subs))))
      (each sub gone
        (put (reg :subs) (sub :id) nil)
        (log/delete-key (reg :store) (string "events/sub/" (sub :id))))
      {:removed (src :name) :subscriptions-removed (length gone)})))

(defn import-rust-bus
  ```Bring a Rust event bus's sources and subscriptions (agent.db's
  `event-bus:` partition: each row's spec is pa-types' EventSourceRecord or
  EventSubscriptionRecord as JSON) into the registry keys of the agent
  `store` that hold none, and into the running `registry` when one is given
  (its timers, watches and webhooks start). A webhook's secret is already
  where its record names it (auth.json's `webhook:<name>`, the shape both
  builds write). A watch's relative path is its owner's working directory's.
  Returns what is left out, each as "<what>: <why>": a watch with a glob or
  whose owner the store does not hold, a worker subscription (the Janet bus
  runs no event workers), and a subscription whose source is not here.```
  [store sources subscriptions &named registry]
  (def kept @[])
  (each spec sources
    (def name (spec :name))
    (def key (string "events/source/" (string name)))
    (def watch (spec :watch))
    (def cwd (get (log/get-key store (string "session/" (spec :ownerSessionId))) :cwd))
    (def path (when watch (if (string/has-prefix? "/" (watch :path)) (watch :path) (when cwd (string cwd "/" (watch :path))))))
    (cond
      (not (and (string? name) (peg/match name-peg name))) (array/push kept (string "source " name ": not a source record"))
      (log/get-key store key) nil
      (and watch (watch :glob)) (array/push kept (string "source " name ": a watch with a glob (the Janet watch takes none)"))
      (and watch (nil? path)) (array/push kept (string "source " name ": a watch of a session this store does not hold"))
      (let [hook (spec :webhook)
            rec {:name name :description (get spec :description "") :schema (unless (or (spec :timer) watch hook) (spec :schema))
                 :owner (spec :ownerSessionId) :defined-at (spec :definedAt) :published-count (get spec :publishedCount 0)
                 :timer (spec :timer) :schedule (when (spec :timer) (timer-schedule (spec :timer)))
                 :watch (when watch {:path (watch :path)}) :path path
                 :webhook (when hook {:path (hook :path) :port (hook :port) :url (hook :url) :auth (hook :auth)
                                      :body-limit (hook :maxBodyBytes) :secret (secret-entry name)})}]
        (log/put-key store key rec)
        (when registry
          (put (registry :sources) name rec)
          (start-source registry rec)))))
  (each spec subscriptions
    (def key (string "events/sub/" (spec :id)))
    (cond
      (log/get-key store key) nil
      (spec :worker) (array/push kept (string "subscription " (spec :id) ": a worker subscription (the Janet bus runs no event workers)"))
      (nil? (log/get-key store (string "events/source/" (spec :source))))
      (array/push kept (string "subscription " (spec :id) ": its source " (spec :source) " is not here"))
      (let [rec {:id (spec :id) :source (spec :source) :filter (unless (empty? (get spec :filter {})) (spec :filter))
                 :prompt (spec :prompt) :delivery-mode (get spec :deliveryMode "follow_up") :label (spec :label)
                 :session (spec :sessionId) :created-at (spec :createdAt) :delivered-count (get spec :deliveredCount 0)}]
        (log/put-key store key rec)
        (when registry (put (registry :subs) (rec :id) rec)))))
  kept)

(defn handle
  ```Serve a kernel's event host call for session `sid` (whose scope is
  `scope`); :unhandled for a call that is not an event call.```
  [reg sid scope call p]
  (case call
    "event.define"
    (do
      # A subscription is removed by its id; every other call names a source.
      (unless (or (and (p :remove) (= (p :kind) "subscription")) (peg/match name-peg (p :name)))
        (errorf "a source name is 1 to 64 lowercase letters, digits, ., - and _, starting with a letter, got %j" (p :name)))
      (cond
        (p :remove) (remove-named reg sid p)
        (= (p :kind) "subscription") (define-subscription reg sid p)
        (define-source reg sid scope p)))
    "event.publish"
    (let [src (or (get-in reg [:sources (p :source)]) (errorf "no source %s" (p :source)))]
      (unless (= (src :owner) sid) (errorf "the source %s belongs to another session" (p :source)))
      (when (or (src :timer) (src :watch) (src :webhook)) (errorf "the source %s publishes its own events" (p :source)))
      (def payload (p :payload))
      (when (> (length (json/encode-string payload)) max-payload-bytes)
        (errorf "the payload is over %d bytes as JSON" max-payload-bytes))
      (def errs (validate (src :schema) payload))
      (unless (empty? errs) (errorf "the payload does not match the source's schema: %s" (string/join errs "; ")))
      (save-source reg (table/to-struct (merge src {:published-count (inc (src :published-count))})))
      (fire reg (src :name) payload sid))
    "event.list"
    {:sources (sort-by |($ :name) (values (reg :sources)))
     :subscriptions (sort-by |($ :created-at) (filter |(= ($ :session) sid) (values (reg :subs))))}
    :unhandled))

(def methods
  ```The wire's event queries: "sources" (every source, with :running
  whether it listens or ticks now) and "subscriptions" (every
  subscription).```
  @{"sources" (fn [rt conn p]
                (def reg (rt :events))
                {:sources (map |(merge $ {:running (truthy? (get-in reg [:running ($ :name)]))})
                               (sort-by |($ :name) (values (reg :sources))))})
    "subscriptions" (fn [rt conn p] {:subscriptions (sort-by |($ :created-at) (values ((rt :events) :subs)))})})

# ------------------------------------------------------------------
# Kernel functions

(def-tool event-define
  ```Define, or redefine, what fires in this session under `name`; :remove
  true removes it. :kind says what:
  "source" (the default): a source this session owns: a bus source with
  :schema, a JSON object schema its payloads are checked against
  ({:type "object" :properties {:env {:type "string"}} :required ["env"]});
  or a timer, :timer {:every "5m"} ({:cron "0 9 * * 1-5"}, {:at
  "2026-12-01T09:00"}, UTC), publishing {:scheduled-for :fired-at}; or a
  watch, :watch {:path "src"}, publishing {:changed :removed} as files
  change; or a webhook, :webhook {:path "/ci"}, listening on loopback for
  POSTs with `Authorization: Bearer <token>` (:token) and `X-Signature-256:
  sha256=<hex HMAC-SHA256 of the body>` (:hmac-secret), each given one
  checked, publishing the JSON body (else {:body text}); its events are
  untrusted, so the turns they start are too. Returns the source's record
  (a webhook's :url, and, with neither secret given, the generated :token,
  shown only here); removing it removes every subscription to it.
  "subscription": subscribes this session to the source `name`: each
  matching event starts a turn reading "[agent-message from event <name>]",
  the event id, :prompt (required) and the payload as JSON. :filter is a
  struct of payload keys and the values they must equal; :delivery-mode
  "follow_up" (default: after a running turn) or "steer" (into it); :label
  names it. Removed by its id as `name`. A session owns at most 32 sources
  and 64 subscriptions.
  "schedule": run :prompt as a new turn per :timer, exactly one of
  {:at "in 30m" | ISO time | seconds}, {:every "30m" | seconds} or
  {:cron "0 9 * * 1-5" | "@daily"} (UTC); a job already named `name` is
  cancelled first. At most 10 live jobs per session; a recurring one fires
  at most every 5 minutes. Kept by the daemon (a run without one raises).
  "heartbeat": a recurring prompt of yours ({:every "5m"} by default) that
  creates or updates the heartbeat `name`; :delivery-mode "steer" (the
  default) or "follow_up"; :status "pause" or "resume".
  A schedule or heartbeat returns its job {:id :prompt :kind :schedule
  :status :next_run_at :last_run_at :run_count :label :last_error
  :created_at}.```
  {:effect :state}
  [name :string &named kind [:maybe [:enum "source" "subscription" "schedule" "heartbeat"]] schema [:maybe :any]
   description [:maybe :string] timer [:maybe :any] watch [:maybe :any] webhook [:maybe :any] prompt [:maybe :string]
   filter [:maybe :any] delivery-mode [:maybe [:enum "steer" "follow_up"]] label [:maybe :string]
   status [:maybe [:enum "pause" "resume"]] remove [:boolean false]]
  (when (and remove (or schema description timer watch webhook prompt filter delivery-mode label status))
    (error "event-define: :remove takes only :kind"))
  (if (index-of kind ["schedule" "heartbeat"])
    ((ctx :host-call) (string "cron." kind)
                      {:name name :prompt prompt :timer timer :delivery-mode delivery-mode :status status :remove remove})
    ((ctx :host-call) "event.define"
                      {:name name :kind kind :schema schema :description description :timer timer :watch watch :webhook webhook
                       :prompt prompt :filter filter :delivery-mode delivery-mode :label label :remove remove})))

(def-tool event-publish
  ```Publish one event of a bus source this session owns: {:event-id
  :matched}, :matched counting the subscriptions it goes to. `payload` is
  checked against the source's schema (an invalid one raises, and nothing is
  delivered) and is at most 8 KiB as JSON. The call does not wait for the
  deliveries.```
  {:effect :state}
  [source :string payload :any]
  ((ctx :host-call) "event.publish" {:source source :payload payload}))

(def-tool event-list
  ```Without :kind, every source on the bus and this session's
  subscriptions: {:sources :subscriptions}. :kind "schedule": this session's
  scheduled jobs, soonest first; :kind "heartbeat": its heartbeats
  ({:heartbeats [...]}); live ones unless :include-inactive.```
  {:effect :read}
  [&named kind [:maybe [:enum "schedule" "heartbeat"]] include-inactive [:boolean false]]
  (if kind
    ((ctx :host-call) "cron.list" {:kind kind :include-inactive include-inactive})
    ((ctx :host-call) "event.list" {})))
