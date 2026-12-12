# Gemini explicit context caching (pa-ai google_cache): the Gemini API's
# v1beta `cachedContents`. A session's request's static prefix
# (`systemInstruction`, `tools`, `toolConfig`) goes into one cache entry per
# session, and each request names the entry (`cachedContent`) instead of
# sending the prefix again.
#
# What Google's reference states is followed as stated: create is `POST
# {root}/cachedContents` with `model: "models/{id}"`, a `ttl` like "300s"
# and the prefix fields; `PATCH {root}/{name}` with {"ttl"} extends it;
# `DELETE {root}/{name}` removes it; explicit caching is for Gemini 3 and
# 2.5. What it leaves unstated is handled so that no turn ever fails
# because of the cache:
#
# - a prefix under the implicit-caching minimum (2,048 tokens on 2.5,
#   4,096 on 3, at four bytes a token) makes no entry;
# - a cached request never sends the prefix fields beside `cachedContent`;
# - a request that named an entry and is refused with 400, 403 or 404 is
#   sent once more uncached, and that prefix is not cached again in the
#   session (`abandon`);
# - a create that fails (or takes longer than 30 s) sends the request
#   uncached, and that prefix is not tried again in the session;
# - only the documented API root (`documented-roots`) is cached.
#
# The state is the session's (by its id); a request without a session is
# never cached, so no entry outlives a session nothing sees end. The
# session's end deletes its entry off its path (`end-session`), and an
# entry whose create was still answering then is deleted once it is made.

(import ../std/http :as http)
(import ../std/json :as json)
(import ../std/sha256 :as sha256)

(def documented-roots
  ```The API roots whose `cachedContents` are used: the Gemini API's own
  (a loopback test server adds its root).```
  @["https://generativelanguage.googleapis.com/v1beta"])

(def- short-ttl 300)
(def- long-ttl 3600)
(def- create-timeout 30)
(def- patch-timeout 15)
(def- delete-timeout 10)
(def- expiry-margin 15)
(def- bytes-per-token 4)
(def- prefix-fields [:systemInstruction :tools :toolConfig])

(def- sessions "session id -> @{:entry :failed}" @{})
(def- stats @{:created 0 :hits 0 :fallbacks 0})

(defn take-stats
  "The cache's counts since the last take ({:created :hits :fallbacks}), reset."
  []
  (def out (table/to-struct stats))
  (eachk k stats (put stats k 0))
  out)

(defn minimum-prefix-tokens
  ```The smallest estimated prefix worth an entry on a model id, or nil for a
  model without documented explicit caching (Gemini 4 or another generation).```
  [model-id]
  (def m (peg/match ~(* "gemini-" (<- (+ "2.5" (* "3" (? (* "." (some (range "09")))))))
                        (+ "-" -1))
                    (string/ascii-lower model-id)))
  (when m (if (= (first m) "2.5") 2048 4096)))

(defn- cache-key
  # The model, root and prefix, and the credential's digest (never the key itself).
  [model-id root prefix-text headers]
  (def credential (string/join (seq [[k v] :pairs headers
                                     :when (index-of (string/ascii-lower k) ["x-goog-api-key" "authorization"])]
                                 (string (string/ascii-lower k) "\0" v "\0"))))
  (sha256/digest (string (length model-id) ":" model-id (length root) ":" root
                         (length prefix-text) ":" prefix-text (sha256/digest credential))))

(defn- send-json
  # One cache API request: its JSON reply ({} for an empty body), nil when it
  # failed or took longer than `limit` seconds.
  [method url headers body env limit]
  (def [ok res] (protect (http/request method url {:headers (merge {"Content-Type" "application/json"} headers)
                                                   :body (when body (json/encode-string body))
                                                   :proxy (http/proxy-for env (http/parse-url url))
                                                   :timeout limit})))
  (when (and ok (< (res :status) 300))
    (if (empty? (string/trim (res :body)))
      {}
      (try (json/decode (res :body)) ([_] nil)))))

(defn- delete-detached
  # Delete an entry off the caller's path; a failed delete leaves it to its TTL.
  [entry]
  (ev/spawn (send-json "DELETE" (string (entry :root) "/" (entry :name)) (entry :headers) nil (entry :env) delete-timeout)))

(defn- state-of [session]
  (or (sessions session) (let [fresh @{:failed @{}}] (put sessions session fresh) fresh)))

(defn- naming [body name]
  (++ (stats :hits))
  (def t (merge body))
  (each f prefix-fields (put t f nil))
  (put t :cachedContent name)
  (table/to-struct t))

(defn- store
  # Keep `entry` as the session's (deleting one a concurrent request stored
  # meanwhile); one made after the session ended is deleted at once.
  [session state entry]
  (when-let [old (state :entry)] (unless (= (old :name) (entry :name)) (delete-detached old)))
  (if (= state (sessions session))
    (put state :entry entry)
    (do (put state :entry nil) (delete-detached entry))))

(defn prepare
  ```The cached form of a generate `body` for `model` at `root`: {:body :key
  :session} naming the session's entry (created or extended as needed), or
  nil to send `body` as it is. Cached only for a request with a
  :session-id, a retention other than :none (`(request :cache-retention)`,
  else PI_CACHE_RETENTION=long, else short: 5 min or 1 h), a model with
  explicit caching, a documented root and a prefix past the model's floor.```
  [model root headers body request env]
  (def session (request :session-id))
  (def retention (or (request :cache-retention) (if (= "long" (get env "PI_CACHE_RETENTION")) :long :short)))
  (def floor (minimum-prefix-tokens (model :id)))
  (def prefix (table/to-struct (tabseq [f :in prefix-fields :when (get body f)] f (body f))))
  (def prefix-text (json/encode-string prefix))
  (when (and session (not= retention :none) floor (index-of root documented-roots)
             (not (empty? prefix)) (>= (div (length prefix-text) bytes-per-token) floor))
    (def ttl (if (= retention :long) long-ttl short-ttl))
    (def key (cache-key (model :id) root prefix-text headers))
    (def state (state-of session))
    (unless (get-in state [:failed key])
      (def now (os/clock :monotonic))
      (def current (state :entry))
      (put state :entry nil)
      (def reusable
        (cond
          (nil? current) nil
          (not= (current :key) key) (do (delete-detached current) nil)
          (<= (current :expires) (+ now expiry-margin)) nil
          current))
      (cond
        # Half its lifetime left: kept as it is.
        (and reusable (> (- (reusable :expires) now) (/ (reusable :ttl) 2)))
        (do (put state :entry reusable) {:body (naming body (reusable :name)) :key key :session session})
        # Past half its lifetime: extended, or given up and made again.
        (and reusable (send-json "PATCH" (string root "/" (reusable :name)) headers {:ttl (string ttl "s")} env patch-timeout))
        (do (store session state (merge reusable {:ttl ttl :expires (+ now ttl)}))
          {:body (naming body (reusable :name)) :key key :session session})
        (do
          (when reusable (delete-detached reusable))
          (def created (send-json "POST" (string root "/cachedContents") headers
                                  (merge prefix {:model (string "models/" (model :id)) :ttl (string ttl "s")})
                                  env create-timeout))
          (def name (when (dictionary? created) (get created :name)))
          (if (and (string? name) (string/has-prefix? "cachedContents/" name))
            (do (++ (stats :created))
              (store session state @{:key key :name name :expires (+ now ttl) :ttl ttl :root root :headers headers :env env})
              {:body (naming body name) :key key :session session})
            (do (++ (stats :fallbacks)) (put (state :failed) key true) nil)))))))

(defn refused?
  "Whether a refusal of a request that named an entry may be the entry's fault (Google does not document the error)."
  [status]
  (truthy? (index-of status [400 403 404])))

(defn abandon
  ```The API refused the request that named the entry (`cached`, from
  `prepare`): the entry is dropped and deleted, its prefix not cached again
  in the session; the caller sends the request uncached.```
  [cached]
  (++ (stats :fallbacks))
  (def state (state-of (cached :session)))
  (put (state :failed) (cached :key) true)
  (when-let [entry (state :entry)]
    (when (= (entry :key) (cached :key))
      (put state :entry nil)
      (delete-detached entry))))

(defn end-session
  "A session ended: its entry is deleted off its path."
  [session]
  (when-let [state (sessions session)]
    (put sessions session nil)
    (when-let [entry (state :entry)] (delete-detached entry))))
