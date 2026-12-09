# Agent trace uploads (ported from pa-core agent_traces): a saved session's
# transcript sent to the Prime Agent Traces endpoint, with the user's consent
# (`agentTraces.enabled` in settings, off unless set), a credential, and a
# durable cursor so an unchanged transcript is never sent again.
#
# A transcript is the store's stream "jsonl/<id>" (src/session.janet); its
# signature is its byte and line count, and the cursor of the last upload is
# the store key "agent-traces/outbox/<id>". A subagent's session uploads under
# its root's id (the trace id), its parent named in X-Parent-Session.
#
# Continuous delivery is fire-and-forget: a session's save calls `note`,
# which only records the session and wakes the store's delivery fiber; the
# fiber owns every read, wait and request (a debounce, at most one upload a
# minute per session, the retries, a server's Retry-After). Nothing on a
# turn's path awaits it. Outcomes are appended to
# <agent dir>/logs/agent-traces.log (rotated past 5 MiB).
#
# The HTTP call is a seam: `http-put` is (fn [url headers body timeout-seconds]
# {:status :headers :body}), raising on a transport failure.

(import ./log :as log)
(import ./auth :as auth)
(import ./settings :as settings)
(import ./transcript :as transcript)
(import ./types :as types)
(import ./schedule :as schedule)
(import ./std/http :as http)
(import ./std/json :as json)

(def max-trace-bytes "The largest transcript uploaded." (* 20 1024 1024))
(def provider-id "The stored credential's provider id." "prime-agent-traces")
(def default-base-url "The traces endpoint's default host." "https://api.primeintellect.ai")
(def request-timeout "Seconds one upload request may take." 15)
(def retriable-statuses "Statuses retried with backoff (429 is rescheduled instead)." [408 425 500 502 503 504])
(def max-retries "Retries after the first request." 3)
(def- retry-base-ms 500)
(def- retry-max-ms 10000)
(def- retry-jitter 0.2)
(def- rate-limit-window-ms 60000)
(def- preview-chars 8000)
(def- max-log-bytes (* 5 1024 1024))
(def- max-pending "The most sessions delivery remembers at once." 256)
(def- parent-depth 32)

(defn- now-ms [] (math/floor (* 1000 (os/clock :realtime))))

(defn credential
  ```The key uploads send, in the Rust release's order: the scope's
  PRIME_AGENT_TRACES_API_KEY, the stored traces credential, PRIME_API_KEY,
  the stored Prime Inference credential. {:key :label}, or nil.```
  [scope auth-path]
  (defn env [k] (let [v (types/scope-getenv scope k)] (when (and v (not (empty? (string/trim v)))) v)))
  (cond
    (env "PRIME_AGENT_TRACES_API_KEY") {:key (env "PRIME_AGENT_TRACES_API_KEY") :label "PRIME_AGENT_TRACES_API_KEY"}
    (get (auth/api-key scope auth-path provider-id) :key)
    {:key ((auth/api-key scope auth-path provider-id) :key) :label "Prime Agent Traces credential"}
    (env "PRIME_API_KEY") {:key (env "PRIME_API_KEY") :label "PRIME_API_KEY"}
    (get (auth/api-key scope auth-path "prime-inference") :key)
    {:key ((auth/api-key scope auth-path "prime-inference") :key) :label "Prime Inference credential"}
    nil))

(defn base-url
  "The endpoint's host: the scope's PRIME_AGENT_TRACES_BASE_URL or the default, without a trailing /api/v1."
  [scope]
  (def v (string/trim (or (types/scope-getenv scope "PRIME_AGENT_TRACES_BASE_URL") "")))
  (def u (string/trimr (if (empty? v) default-base-url v) "/"))
  (string/trimr (if (string/has-suffix? "/api/v1" u) (string/slice u 0 -8) u) "/"))

(defn encode-uri-component
  "Percent-encode every byte but letters, digits and -_.!~*'()."
  [text]
  (def out @"")
  (each b text
    (if (or (<= 65 b 90) (<= 97 b 122) (<= 48 b 57) (index-of b (string/bytes "-_.!~*'()")))
      (buffer/push-byte out b)
      (buffer/push out (string/format "%%%02X" b))))
  (string out))

(defn response-message
  "An error response's message: its error.message, detail or message, the raw text, or the status."
  [status body]
  (def text (string/trim (or body "")))
  (if (empty? text)
    (string "HTTP " status)
    (let [[ok v] (protect (json/decode text))
          pick |(when (and (string? $) (not (empty? (string/trim $)))) (string/trim $))]
      (or (and ok (dictionary? v)
               (or (pick (get-in v [:error :message])) (pick (v :detail)) (pick (v :message))))
          text))))

(def- months {"Jan" 0 "Feb" 1 "Mar" 2 "Apr" 3 "May" 4 "Jun" 5 "Jul" 6 "Aug" 7 "Sep" 8 "Oct" 9 "Nov" 10 "Dec" 11})

(defn retry-after-ms
  ```A Retry-After value in milliseconds, at most `cap`: seconds, or an
  HTTP-date (`Sun, 06 Nov 1994 08:49:37 GMT`) from `now` (ms). nil when absent
  or unreadable.```
  [value cap &opt now]
  (def v (string/trim (or value "")))
  (def seconds (scan-number v))
  (cond
    (empty? v) nil
    (and seconds (>= seconds 0)) (min cap (math/ceil (* 1000 seconds)))
    (when-let [m (peg/match ~(* (thru ",") (any " ") (<- (some (range "09"))) (some " ") (<- (some (range "az" "AZ"))) (some " ") (<- (some (range "09"))) (some " ") (<- (some (range "09"))) ":" (<- (some (range "09"))) ":" (<- (some (range "09"))) (some " ") "GMT") v)
               month (months (m 1))]
      (def at (* 1000 (os/mktime {:year (scan-number (m 2)) :month month :month-day (dec (scan-number (m 0)))
                                  :hours (scan-number (m 3)) :minutes (scan-number (m 4)) :seconds (scan-number (m 5))})))
      (min cap (max 0 (- at (or now (now-ms))))))))

(defn retry-delay
  "The backoff before retry `index` (0-based): 500 ms doubling to 10 s, within ±20%."
  [index]
  (math/round (* (min retry-max-ms (* retry-base-ms (math/pow 2 (min index 16))))
                 (+ (- 1 retry-jitter) (* 2 retry-jitter (math/random))))))

# ------------------------------------------------------------------
# A session's transcript

(defn- header-of [store id]
  (def first-line (first (log/read-stream store (string "jsonl/" id) 0)))
  (def row (when first-line (transcript/parse-row first-line)))
  (when (and row (= (row :type) "session") (string? (row :id)) (string? (row :timestamp)) (string? (row :cwd))
             (or (nil? (row :parentSession)) (string? (row :parentSession))))
    row))

(defn- session-named
  "The id of the session a header's parentSession names: its id, or its transcript's locator."
  [store name]
  (if (log/get-key store (string "session/" name))
    name
    (some |(let [r (log/get-key store $)] (when (= (r :locator) name) (r :id)))
          (log/keys-with-prefix store "session/"))))

(defn trace-context
  ```[trace-id parent-id] of session `id` with header `header`: the trace id is
  the root of its parent chain (at most 32 deep), the parent its immediate
  parent's id.```
  [store id header]
  (var trace id)
  (var parent nil)
  (var h header)
  (var depth 0)
  (while (and h (h :parentSession) (< depth parent-depth))
    (def pid (session-named store (h :parentSession)))
    (def ph (when pid (header-of store pid)))
    (if ph
      (do (when (zero? depth) (set parent (ph :id)))
        (set trace (ph :id))
        (set h ph))
      (set h nil))
    (++ depth))
  [trace parent])

(defn git-context
  ```[repo commit] of a transcript: the first git_state row on the walk from
  its last row to the root, else its header's git.```
  [rows header]
  (def by-id @{})
  (var leaf nil)
  (each r rows
    (when (and (string? (r :id)) (not= (r :type) "session"))
      (put by-id (r :id) r)
      (set leaf (r :id))))
  (var found nil)
  (var current (by-id leaf))
  (var steps 0)
  (while (and current (not found) (<= steps (length by-id)))
    (when (and (= (current :type) "git_state") (dictionary? (current :git)))
      (set found [(get-in current [:git :repoUrl]) (get-in current [:git :commit])]))
    (set current (by-id (current :parentId)))
    (++ steps))
  (or found [(get-in header [:git :repoUrl]) (get-in header [:git :commit])]))

(defn- signature [lines] {:bytes (sum (map length lines)) :lines (length lines)})

(defn- outbox-key [id] (string "agent-traces/outbox/" id))

(defn enabled?
  "Whether the user consented to trace sharing (`agentTraces.enabled`); unreadable settings consent to nothing."
  [agent-dir cwd]
  (def [ok conf] (protect (settings/load agent-dir cwd)))
  (and ok (= true (get-in conf [:agentTraces :enabled]))))

(defn preview
  ```What an upload of session `id` would send: {:session-id :trace-id
  :parent-id :cwd :size :max-bytes :uploadable :endpoint :git-repo
  :git-commit :content-preview :truncated}, or {:status s} (:no-session,
  :empty-session, :invalid-session).```
  [store id scope &opt max-chars]
  (def lines (log/read-stream store (string "jsonl/" id)))
  (def header (header-of store id))
  (def body (string/join lines))
  (cond
    (empty? lines) {:status :no-session}
    (empty? (string/trim body)) {:status :empty-session}
    (nil? header) {:status :invalid-session :message "Session file is missing a valid session header"}
    (let [[trace parent] (trace-context store id header)
          [repo commit] (git-context (transcript/rows lines) header)
          cap (max 256 (or max-chars preview-chars))
          marker "\n... middle of trace omitted ...\n"
          room (- cap (length marker))
          truncated (> (length body) cap)]
      {:session-id (header :id) :trace-id trace :parent-id parent :cwd (header :cwd)
       :size (length body) :max-bytes max-trace-bytes :uploadable (<= (length body) max-trace-bytes)
       :endpoint (string (base-url scope) "/api/v1/agent-traces/sessions/" (encode-uri-component (header :id)))
       :git-repo repo :git-commit commit :truncated truncated
       :content-preview (if truncated
                          (string (string/trimr (string/slice body 0 (math/ceil (/ room 2)))) marker
                                  (string/triml (string/slice body (- (length body) (div room 2)))))
                          (string/trimr body))})))

(defn- default-put [url headers body timeout]
  (http/request "PUT" url {:headers headers :body body :timeout timeout}))

(defn upload
  ```Upload session `id`'s transcript. Options: :scope (whose environment
  holds the credentials and base URL), :auth-path, :require-enabled (the
  consent and the cursor apply: an automatic upload; default true),
  :agent-dir, :http-put (the HTTP seam), :sleep (fn [ms], the retry waits).
  Returns {:status s ...}: :uploaded {:session-id :trace-id :bytes-stored
  :key}, :disabled, :unchanged, :missing-credentials, :no-session,
  :empty-session, :invalid-session, :too-large {:size}, or :failed
  {:status-code :message :retry-after-ms}.```
  [store id &named scope auth-path require-enabled agent-dir http-put sleep]
  (def require-enabled (if (nil? require-enabled) true require-enabled))
  (def send (or http-put default-put))
  (def sleep (or sleep |(ev/sleep (/ $ 1000))))
  (def lines (log/read-stream store (string "jsonl/" id)))
  (def sig (signature lines))
  (def header (header-of store id))
  (defn consent [] (or (not require-enabled) (enabled? agent-dir (scope :cwd))))
  (cond
    (and require-enabled (not (enabled? agent-dir (scope :cwd)))) {:status :disabled}
    (empty? lines) {:status :no-session}
    (> (sig :bytes) max-trace-bytes) {:status :too-large :size (sig :bytes)}
    (empty? (string/trim (string/join lines))) {:status :empty-session}
    (and require-enabled (deep= sig (log/get-key store (outbox-key id)))) {:status :unchanged}
    (nil? header) {:status :invalid-session :message "Session file is missing a valid session header"}
    (let [cred (credential scope auth-path)]
      (if (nil? cred)
        {:status :missing-credentials}
        (let [body (string/join lines)
              [trace parent] (trace-context store id header)
              [repo commit] (git-context (transcript/rows lines) header)
              headers (merge {"Authorization" (string "Bearer " (cred :key))
                              "Content-Type" "application/x-ndjson" "Accept" "application/json"
                              "X-Trace-Id" trace "X-Cwd" (header :cwd) "X-Agent-Version" "janet"}
                             (if parent {"X-Parent-Session" parent} {})
                             (if repo {"X-Git-Repo" repo} {})
                             (if commit {"X-Git-Commit" commit} {}))
              url (string (base-url scope) "/api/v1/agent-traces/sessions/" (encode-uri-component (header :id)))]
          # Retriable statuses and transport failures back off; a 503 honors Retry-After.
          (var attempt 0)
          (var outcome nil)
          (while (nil? outcome)
            (def [ok r] (if (consent) (protect (send url headers body request-timeout)) [true :withdrawn]))
            (cond
              (= r :withdrawn) (set outcome {:status :disabled})
              (and ok (not (index-of (r :status) retriable-statuses))) (set outcome r)
              (>= attempt max-retries) (set outcome (if ok r {:failed (string r)}))
              (do
                (sleep (or (when (and ok (= 503 (r :status)))
                             (retry-after-ms (get-in r [:headers "retry-after"]) rate-limit-window-ms))
                           (retry-delay attempt)))
                (++ attempt))))
          (cond
            (outcome :failed) {:status :failed :message (outcome :failed)}
            (= (outcome :status) :disabled) outcome
            (not (<= 200 (outcome :status) 299))
            {:status :failed :status-code (outcome :status)
             :message (response-message (outcome :status) (outcome :body))
             :retry-after-ms (retry-after-ms (get-in outcome [:headers "retry-after"]) (dec (math/pow 2 31)))}
            (let [[ok data] (protect (json/decode (or (outcome :body) "")))
                  data (if (and ok (dictionary? data)) data {})]
              (log/put-key store (outbox-key id) sig)
              {:status :uploaded :session-id (or (data :session_id) (header :id))
               :trace-id (or (data :trace_id) trace)
               :bytes-stored (or (data :bytes_stored) (sig :bytes)) :key (data :key)})))))))

(defn log-line
  "The trace log's line for an upload's result, or nil for one it does not record."
  [result id]
  (when-let [text (case (result :status)
                    :uploaded (string "uploaded session " (result :session-id) " (" (result :bytes-stored) " bytes)")
                    :failed (string "upload failed" (if (result :status-code) (string " (HTTP " (result :status-code) ")") "")
                                    ": " (result :message))
                    :too-large (string "upload skipped: session is " (result :size) " bytes (limit " max-trace-bytes ")")
                    :invalid-session (string "upload skipped: " (result :message))
                    :missing-credentials "upload skipped: no Prime credential configured (run /traces login)"
                    nil)]
    (string "[" (schedule/iso (now-ms)) "] " text " [" id "]")))

(defn append-log
  "Append `line` to the agent dir's trace log, rotating it to agent-traces.log.old past 5 MiB."
  [agent-dir line]
  (def dir (string agent-dir "/logs"))
  (def path (string dir "/agent-traces.log"))
  (unless (os/stat dir) (os/mkdir dir))
  (when (> (get (os/stat path) :size 0) max-log-bytes)
    (when (os/stat (string path ".old")) (os/rm (string path ".old")))
    (os/rename path (string path ".old")))
  (def f (file/open path :a))
  (defer (file/close f) (file/write f line "\n")))

# ------------------------------------------------------------------
# Continuous delivery

(defn delivery
  ```The store's delivery state, made on first use. Options (first use only):
  :debounce-ms (1000), :min-interval-ms (60000), :http-put and :sleep (as
  `upload`). The state holds :pending (id -> {:scope :due}), :last-start,
  :not-before, :results (the last result per session) and :running.```
  [store &named debounce-ms min-interval-ms http-put sleep]
  (or (store :trace-delivery)
      (let [d @{:pending @{} :last-start @{} :not-before @{} :results @{} :running false
                :wake (ev/chan 1) :debounce-ms (or debounce-ms 1000) :min-interval-ms (or min-interval-ms 60000)
                :http-put http-put :sleep sleep}]
        (put store :trace-delivery d)
        d)))

(defn- deadline [d id now]
  (max (+ now (d :debounce-ms))
       (+ (get-in d [:last-start id] (- math/inf)) (d :min-interval-ms))
       (get-in d [:not-before id] (- math/inf))))

(defn- deliver [store d]
  (def agent-dir (let [p (store :path)] (string/slice p 0 (or (last (string/find-all "/" p)) 0))))
  (while (not (empty? (d :pending)))
    (def now (now-ms))
    (def [id entry] (reduce (fn [best kv] (if (or (nil? best) (< ((kv 1) :due) ((best 1) :due))) kv best))
                            nil (pairs (d :pending))))
    (if (> (entry :due) now)
      # Sleep until the earliest due upload, or until a note wakes the fiber.
      (try (ev/with-deadline (/ (- (entry :due) now) 1000) (ev/take (d :wake))) ([_] nil))
      (do
        (put (d :pending) id nil)
        (put-in d [:last-start id] now)
        (def scope (entry :scope))
        (def [ok r] (protect (upload store id :scope scope :auth-path (auth/auth-path agent-dir)
                                     :agent-dir agent-dir :http-put (d :http-put) :sleep (d :sleep))))
        (def result (if ok r {:status :failed :message (string r)}))
        (put-in d [:results id] result)
        (when-let [line (log-line result id)] (append-log agent-dir line))
        # A transient failure (no status, 429 or a retriable status) is tried again.
        (when (and (= (result :status) :failed)
                   (or (nil? (result :status-code)) (index-of (result :status-code) [429 ;retriable-statuses])))
          (when-let [ms (result :retry-after-ms)] (put-in d [:not-before id] (+ (now-ms) ms)))
          (unless ((d :pending) id)
            (put (d :pending) id {:scope scope :due (deadline d id (now-ms))})))))))

(defn note
  ```Record that session `id` (run in `scope`) saved new rows: when the user
  consented, its upload is scheduled on the store's delivery fiber. Never
  waits on delivery; returns at once.```
  [store id scope]
  (def p (store :path))
  (def agent-dir (string/slice p 0 (or (last (string/find-all "/" p)) 0)))
  (when (enabled? agent-dir (scope :cwd))
    (def d (delivery store))
    (when (or ((d :pending) id) (< (length (d :pending)) max-pending))
      (put (d :pending) id {:scope scope :due (deadline d id (now-ms))})
      (if (d :running)
        (when (zero? (ev/count (d :wake))) (ev/give (d :wake) true))
        (do
          (put d :running true)
          (ev/go (fn []
                   (defer (put d :running false)
                     (deliver store d)))))))))
