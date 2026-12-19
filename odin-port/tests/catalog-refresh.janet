# The live model catalog (agent/catalog.janet; Rust's pa-models fetch.rs, cache.rs,
# chain.rs) against loopback fixtures (tests/http-server.janet /catalog/...): what is fetched
# and how (ETag, 304), the hourly gate and forced refreshes, the cache file Rust reads, the
# merge with the curated rows and models.json's layer, pinning to the built-in transports,
# and that a failure of any kind keeps the last good snapshot. PI_OFFLINE (set by
# run-tests.sh) makes no request at all.
(def port (or (os/getenv "PRIME_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def base (string (or (os/getenv "TMPDIR") "/tmp") "/prime-catalog-" (os/time) "-" (math/floor (* 1e9 (math/random)))))

(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/lstat p) (os/rm p)))

(defn fetch [path]
  (def body @"")
  (def r (http-stream {:url (string origin path) :method "GET"} (fn [_ chunk] (buffer/push body chunk) nil)))
  [(r :status) (string body)])
(defn stats [] (json-decode ((fetch "/catalog/stats") 1)))
(defn fetches [] ((stats) :count))

(defn catalog-at [url dir &opt custom]
  (open-model-catalog (standard-registry) :templates builtin-templates :dir dir :url (string origin url)
                      :custom custom))
(defn model [catalog p id] (provider-model (catalog :registry) p id))

(def server (os/spawn [(os/getenv "PRIME_ODIN") "agent/json.janet" "tests/http-server.janet"] :p))
(os/mkdir base)
(defer (do (os/proc-kill server) (os/proc-wait server) (remove-tree base))
  (var ready false)
  (for _ 0 200
    (unless ready
      (set ready (= 200 (first (try (fetch "/ready") ([_] [0])))))
      (unless ready (os/sleep 0.025))))
  (assert ready "fixture server did not start")

  # Offline: no request at all, and the curated rows stand.
  (assert (catalog-offline?) "run-tests.sh sets PI_OFFLINE")
  (def offline (catalog-at "/catalog/v1.json" (string base "/offline")))
  (assert (nil? (refresh-catalog offline :force true)))
  (assert (= 0 (fetches)))
  (assert (= 400000 ((model offline :openai "gpt-5") :context)))
  (os/setenv "PI_OFFLINE" nil)

  # A forced refresh fetches the catalog and lays its rows over the curated ones.
  (def dir (string base "/agent"))
  (def catalog (catalog-at "/catalog/v1.json" dir))
  (def rows (refresh-catalog catalog :force true))
  (assert (= 1 (fetches)))
  (assert (nil? ((stats) :if-none-match)) "the first fetch has no ETag to send")
  (def gpt5 (model catalog :openai "gpt-5"))
  (assert (= 300000 (gpt5 :context)) "the catalog wins on what it states")
  (assert (= 64000 (gpt5 :max-output)))
  (assert (deep= [2 20 0.2 0] [;(gpt5 :cost)]))
  (assert (deep= {:off false} (gpt5 :thinking-levels)) "what only the curated row records stays")
  (assert (= 50000 ((model catalog :openai "gpt-fixture-new") :context)) "a new model is added")
  (assert (nil? (model catalog :openai "moved")) "a row on another baseUrl is not pinned")
  (assert (nil? (model catalog :openai "fixture-chat")) "a row on another api is not pinned")
  (assert (nil? (model catalog :openai "bad")) "an entry failing the schema is skipped")
  (assert (= (rows :openai) (get-in catalog [:snapshot :rows :openai])))

  # The cache file is Rust's: {url, scope, fetchedAt, etag, payload}.
  (def cache-path (string dir "/models/provider-model-catalog.v1.json"))
  (def cached (json-decode (slurp cache-path)))
  (assert (= (string origin "/catalog/v1.json") (cached :url)))
  (assert (= "public" (cached :scope)))
  (assert (and (number? (cached :fetchedAt)) (= (cached :fetchedAt) (math/floor (cached :fetchedAt))) (> (cached :fetchedAt) 1.7e12)))
  (assert (= `"cat-1"` (cached :etag)))
  (assert (= 1 (get-in cached [:payload :schemaVersion])))
  (assert (= 6 (length (get-in cached [:payload :models]))) "the payload is kept as fetched")

  # Within the hour an unforced refresh makes no request; a forced one revalidates (304).
  (refresh-catalog catalog)
  (assert (= 1 (fetches)))
  (def before ((catalog :snapshot) :fetched-at))
  (refresh-catalog catalog :force true)
  (assert (= 2 (fetches)))
  (assert (= `"cat-1"` ((stats) :if-none-match)) "the cached ETag is sent")
  (assert (>= ((catalog :snapshot) :fetched-at) before) "a 304 renews the snapshot")
  (assert (= 50000 ((model catalog :openai "gpt-fixture-new") :context)))

  # A new process reads the cache without fetching; a cache for another URL is not used.
  (def reopened (catalog-at "/catalog/v1.json" dir))
  (assert (= 2 (fetches)))
  (assert (= 50000 ((model reopened :openai "gpt-fixture-new") :context)))
  (assert (nil? (model (catalog-at "/catalog/v2.json" dir) :openai "gpt-fixture-new")))
  # Eleventh review: the cache is read bounded (twice the fetch's 8 MiB); a larger one is not used.
  (def padded (string base "/padded"))
  (os/mkdir padded)
  (os/mkdir (string padded "/models"))
  (spit (string padded "/models/provider-model-catalog.v1.json")
        (string (slurp (string dir "/models/provider-model-catalog.v1.json")) (string/repeat " " (* 16 1024 1024))))
  (assert (nil? (model (catalog-at "/catalog/v1.json" padded) :openai "gpt-fixture-new")) "an oversized cache is not read")

  # models.json's layer wins over the catalog, whatever lands later.
  (def custom {:patches {:openai {"gpt-5" {:context 123456}}}
               :models {:openai {"mine" {:reasoning false :max-output 16384}}}})
  (def layered (catalog-at "/catalog/v2.json" (string base "/layered") custom))
  (refresh-catalog layered :force true)
  (assert (= 3 (fetches)))
  (assert (= 123456 ((model layered :openai "gpt-5") :context)))
  (assert (= 64000 ((model layered :openai "gpt-5") :max-output)))
  (assert (= 60000 ((model layered :openai "gpt-fixture-new") :context)))
  (assert (model layered :openai "mine"))

  # Every failure keeps the last good snapshot (and its cache file).
  (def cache-text (string (slurp cache-path)))
  (each path ["/catalog/invalid.json" "/catalog/broken.json" "/catalog/redirect.json" "/catalog/big.json"]
    (put catalog :url (string origin path))
    (def n (fetches))
    (refresh-catalog catalog :force true)
    (assert (= (+ n 1) (fetches)) path)
    (assert (= 50000 ((model catalog :openai "gpt-fixture-new") :context)) path)
    (assert (= cache-text (string (slurp cache-path))) path))
  # Without a snapshot, nothing is in force and nothing is written.
  (def fresh (catalog-at "/catalog/invalid.json" (string base "/fresh")))
  (assert (nil? (refresh-catalog fresh :force true)))
  (assert (not (os/stat (string base "/fresh/models/provider-model-catalog.v1.json"))))

  # Concurrent refreshes share one fetch.
  (def shared (catalog-at "/catalog/slow.json" (string base "/shared")))
  (def n (fetches))
  (def done (ev/chan 2))
  (for _ 0 2 (ev/spawn (ev/give done (refresh-catalog shared :force true))))
  (def [a b] [(ev/take done) (ev/take done)])
  (assert (= (+ n 1) (fetches)) "one fetch")
  (assert (and a (= a b)))

  # The daemon's loop: a forced refresh at once; stopping it ends the loop.
  (def daemon-catalog (catalog-at "/catalog/v2.json" (string base "/daemon")))
  (def m (fetches))
  (start-catalog-refresh daemon-catalog)
  (var refreshed false)
  (for _ 0 400
    (unless refreshed
      (set refreshed (truthy? (daemon-catalog :snapshot)))
      (unless refreshed (ev/sleep 0.01))))
  (assert refreshed "the daemon's first refresh did not land")
  (assert (= 60000 ((model daemon-catalog :openai "gpt-fixture-new") :context)))
  (stop-catalog-refresh daemon-catalog)
  (assert (nil? (daemon-catalog :loop)))

  # --- Prime Inference's credentialed catalog (pa-models prime_inference.rs) -------------
  # The credential is the provider's (here the test key, bound natively to the loopback
  # fixture); the native transport injects it, Janet only names it.
  (def pi-templates (merge builtin-templates
                           {:prime-inference (merge (builtin-templates :prime-inference) {:credential "PRIME_TEST_KEY"})}))
  (defn prime-at [url dir &opt templates]
    (open-model-catalog (standard-registry) :templates (or templates pi-templates) :dir dir
                        :url (string origin "/catalog/v1.json") :prime-url (string origin url)))
  (defn prime-fetches [] (get (stats) :prime-count 0))
  (os/setenv "PRIME_TEAM_ID" " team-a ")
  (def pdir (string base "/prime"))
  (def pc (prime-at "/catalog/prime/models" pdir))
  (assert (= (native/credential-scope "PRIME_TEST_KEY" "team-a") ((pc :prime) :scope)))
  (assert (= 64 (length ((pc :prime) :scope))))
  # Thirteenth review: only the Prime Inference credential has a scope. A host started without
  # PRIME_INFERENCE_CREDENTIAL (so PRIME_API_KEY) refuses the test key, which it holds bound.
  (def scope-probe (string base "/scope-probe.janet"))
  (spit scope-probe `(print (string/format "%j" [(native/credential-scope "PRIME_TEST_KEY" "team-a") (native/credential-scope "PRIME_API_KEY" "team-a")]))`)
  (def scoped (os/spawn [(os/getenv "PRIME_ODIN") scope-probe] :pe
                        {"PRIME_TEST_KEY" "test-secret" "PRIME_CREDENTIAL_BINDINGS" (string "PRIME_TEST_KEY=" origin)
                         "PATH" (os/getenv "PATH") :out :pipe}))
  (def scoped-out (string/trim (string (:read (scoped :out) :all))))
  (assert (= 0 (os/proc-wait scoped)))
  (assert (= "(nil nil)" scoped-out) scoped-out)
  (os/setenv "PI_OFFLINE" "1")
  (refresh-catalog pc :force true)
  (assert (= 0 (prime-fetches)) "PI_OFFLINE: no request")
  (os/setenv "PI_OFFLINE" nil)
  (refresh-catalog pc :force true)
  (assert (= 1 (prime-fetches)))
  (assert (= "Bearer test-secret" ((stats) :authorization)) "the credential, injected natively")
  (assert (= "team-a" ((stats) :team)))
  (defn pim [c id] (model c :prime-inference id))
  (def opus (pim pc "anthropic/claude-opus-4.6"))
  (assert (= 500000 (opus :context)))
  (assert (= 64000 (opus :max-output)))
  (assert (deep= [4 20 0.5 6.25] [;(opus :cost)]) "the template's cache prices stand in")
  (assert (deep= {:off "none" :minimal false :low "low" :medium false :high "high" :xhigh false :max false}
                 (opus :thinking-levels)) "the declared efforts")
  (assert (= true (opus :reasoning-effort)))
  (assert (deep= {:minimal false :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max false}
                 ((pim pc "openai/gpt-5.5") :thinking-levels)) "no declarations: the template's map")
  (def deepseek (pim pc "deepseek/deepseek-v4-pro"))
  (assert (= :openrouter (deepseek :thinking-format)) "a toggle route without effort")
  (assert (deep= {:minimal false :low false :medium false :high "high" :xhigh false :max false} (deepseek :thinking-levels)))
  (assert (= false (deepseek :reasoning-effort)))
  (def glm (pim pc "z-ai/glm-5.3"))
  (assert (= :zai (glm :thinking-format)))
  (assert (nil? (glm :thinking-levels)) "declared, with no reasoning parameter: no map")
  (def private (pim pc "internal/secret-model:beta"))
  (assert (and (= 100000 (private :context)) (= 8000 (private :max-output)) (= false (private :reasoning))))
  (assert (= false (private :developer-role)) "a new row gets the conservative default")
  (assert (deep= [10 50 1 12.5] [;((pim pc "anthropic/claude-new") :cost)]) "anthropic/ cache economics")
  (each id ["anthropic/claude-fable-5" "moonshotai/kimi-k2.6" "no-tools/model" "partial/new" "unpriced/model" "null/specs"]
    (assert (nil? (pim pc id)) (string id " is not in the live section")))
  # Rust's cache file and scope.
  (def pi-cache (string pdir "/models/prime-inference-models-cache.json"))
  (def pi-cached (json-decode (slurp pi-cache)))
  (assert (= (string origin "/catalog/prime/models") (pi-cached :url)))
  (assert (= ((pc :prime) :scope) (pi-cached :scope)))
  (assert (= `"pi-1"` (pi-cached :etag)))
  (assert (= 11 (length (get-in pi-cached [:payload :data]))))
  (assert (not (string/find "test-secret" (slurp pi-cache))) "the key itself is never written")
  # Read back by the same scope; another team's is not used.
  (assert (= 500000 ((pim (prime-at "/catalog/prime/models" pdir) "anthropic/claude-opus-4.6") :context)))
  (os/setenv "PRIME_TEAM_ID" "team-b")
  (def other (prime-at "/catalog/prime/models" pdir))
  (assert (nil? ((other :prime) :snapshot)) "a cache of another scope")
  (assert (pim other "anthropic/claude-fable-5") "the curated rows stand")
  (os/setenv "PRIME_TEAM_ID" "team-a")
  # The hourly gate, then a forced revalidation (304).
  (refresh-catalog pc)
  (assert (= 1 (prime-fetches)))
  (refresh-catalog pc :force true)
  (assert (= 2 (prime-fetches)))
  (assert (= 500000 ((pim pc "anthropic/claude-opus-4.6") :context)))
  # A thin payload fails the coverage gate: the last good snapshot stays.
  (put (pc :prime) :url (string origin "/catalog/prime-thin/models"))
  (refresh-catalog pc :force true)
  (assert (= 3 (prime-fetches)))
  (assert (= 5 (get-in (pim pc "openai/gpt-5.5") [:cost 0])) "the thin payload's price did not land")
  # A 401 clears that scope: snapshot and file; the curated rows come back.
  (put (pc :prime) :url (string origin "/catalog/prime-denied/models"))
  (refresh-catalog pc :force true)
  (assert (nil? ((pc :prime) :snapshot)))
  (assert (not (os/stat pi-cache)))
  (assert (= 1000000 ((pim pc "anthropic/claude-opus-4.6") :context)))
  (assert (pim pc "anthropic/claude-fable-5"))
  (assert (nil? (pim pc "internal/secret-model:beta")))
  # The credential reaches only its bound origin: elsewhere the request is refused natively.
  (def elsewhere (open-model-catalog (standard-registry) :templates pi-templates :dir (string base "/elsewhere")
                                     :url (string origin "/catalog/v1.json")
                                     :prime-url (string "http://localhost:" port "/catalog/prime/models")))
  (def before-elsewhere (prime-fetches))
  (refresh-catalog elsewhere :force true)
  (assert (= before-elsewhere (prime-fetches)) "never sent")
  (assert (nil? ((elsewhere :prime) :snapshot)))
  # Without the credential there is no Prime Inference layer.
  (assert (nil? ((open-model-catalog (standard-registry) :templates builtin-templates) :prime)) "PRIME_API_KEY is unset")
  (os/setenv "PRIME_TEAM_ID" nil)
  (os/setenv "PI_OFFLINE" "1"))
(print "Catalog refresh fixtures passed")
