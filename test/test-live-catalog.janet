# The live model catalog (pa-models schema.rs, pinning.rs, fetch.rs,
# cache.rs and chain.rs tests): parsing, pinning to the compiled
# transports, the bounded fetch, the cache file and the coalesced refresh.
(use ./harness)
(import ../src/ai/live-catalog :as live)
(import ../src/ai/models :as models)
(import ../src/std/http :as http)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-live-catalog-" (os/time) "-" (math/floor (* 1000 (os/clock)))))
(os/mkdir tmp)
(var n 0)
(defn fresh-dir [] (++ n) (def d (string tmp "/d" n)) (os/mkdir d) d)

(defn raw-entry [id &opt fields]
  (merge {"id" id "name" (string "Model " id) "api" "anthropic-messages" "provider" "anthropic"
          "baseUrl" "https://api.anthropic.com" "reasoning" true "input" ["text" "image"]
          "cost" {"input" 3 "output" 15 "cacheRead" 0.3 "cacheWrite" 3.75} "contextWindow" 200000 "maxTokens" 64000}
         (or fields {})))

(defn payload [& entries] {"schemaVersion" 1 "models" entries})

(deftest entries-become-model-entries-and-invalid-ones-are-skipped
  (is= @[{:id "m1" :name "Model m1" :api "anthropic-messages" :provider :anthropic :base-url "https://api.anthropic.com"
          :reasoning true :input ["text" "image"] :input-price 3 :output-price 15 :cache-read-price 0.3
          :cache-write-price 3.75 :context 200000 :max-output 64000
          :thinking-levels @{:off :null :high "high"} :compat @{:supportsLongCacheRetention true}}]
       (live/parse (payload (raw-entry "m1" {"thinkingLevelMap" {"off" :null "high" "high"}
                                             "compat" {"supportsLongCacheRetention" true}})
                            (raw-entry "unknown-field" {"surprise" 1})
                            (raw-entry "bad-compat" {"compat" {"maxTokensField" "max_tokens"}})
                            (raw-entry "bad-window" {"contextWindow" 0})
                            (raw-entry "bad\ncontrol")
                            (raw-entry "bad-input" {"input" ["text" "audio"]})))))

(deftest catalog-level-refusals
  (throws (live/parse {"schemaVersion" 2 "models" [(raw-entry "a")]}) "Unsupported model catalog schema version")
  (throws (live/parse (payload)) "Invalid model catalog model count")
  (throws (live/parse (payload (raw-entry "a") (raw-entry "a"))) `Duplicate model catalog entry ["anthropic","a"]`)
  (throws (live/parse (payload (raw-entry "a" {"maxTokens" -1}))) "Model catalog has no compatible entries"))

(deftest openai-completions-compat-values-are-checked
  (defn ok? [compat]
    (truthy? (first (protect (live/parse (payload (raw-entry "c" {"api" "openai-completions" "compat" compat})))))))
  (is= @[true true false true false]
       (map ok? [{"maxTokensField" "max_tokens"} {"openRouterRouting" {"only" ["a"] "sort" {"by" "price"}}}
                 {"openRouterRouting" {"only" "a"}} {"vercelGatewayRouting" {"order" ["x"]}} {"supportsStore" "yes"}])))

(deftest pinning-keeps-compiled-transports-and-their-headers
  (def compiled [{:provider :p :id "exact" :api "a" :base-url "https://p" :headers {"X-Exact" "1"}}
                 {:provider :p :id "other" :api "a" :base-url "https://p" :headers {"X-Transport" "1"}}])
  (defn e [id &opt fields] (merge {:provider :p :id id :api "a" :base-url "https://p"} (or fields {})))
  (is= @[{:provider :p :id "exact" :api "a" :base-url "https://p" :headers {"X-Exact" "1"}}
         {:provider :p :id "new" :api "a" :base-url "https://p" :headers {"X-Transport" "1"}}]
       (live/pin [(e "exact") (e "new") (e "elsewhere" {:base-url "https://evil"}) (e "pi" {:provider :prime-inference})]
                 compiled))
  (throws (live/pin [(e "x" {:api "b"})] compiled) "Catalog has no models supported by this client"))

(deftest offline-values
  (is= @[true true true true false false false]
       (map |(live/offline? {"PI_OFFLINE" $}) ["1" "true" "YES" " Yes " "0" "no" "maybe"])))

(defn catalog-server
  ```A catalog endpoint answering from `answers` (a function of the request
  and the call count); records each request.```
  [answer]
  (def seen @[])
  (def server (http/serve "127.0.0.1" 0 (fn [req] (array/push seen req) (answer req (length seen)))))
  [server seen (string "http://127.0.0.1:" (in (net/localname server) 1) "/catalog.v1.json")])

(def online {"PI_OFFLINE" "0"})

(deftest the-fetch-refuses-redirects-and-oversized-bodies
  (def big (string/repeat "x" (+ 1 (* 8 1024 1024))))
  (def [server _ url]
    (catalog-server (fn [req _] (case (req :target)
                                  "/redirect" {:status 302 :headers {"Location" "https://elsewhere"} :body ""}
                                  "/missing" {:status 404 :body "no"}
                                  "/big" {:status 200 :body big}
                                  {:status 200 :headers {"ETag" `"v1"`} :body "{}"}))))
  (def base (string/slice url 0 (string/find "/catalog" url)))
  (defer (:close server)
    (throws (live/fetch (string base "/redirect") nil {}) "Catalog request refused a redirect")
    (throws (live/fetch (string base "/missing") nil {}) "Catalog request failed with status 404")
    (throws (live/fetch (string base "/big") nil {}) "Catalog is too large")
    (is= {:body "{}" :etag `"v1"`} (live/fetch url nil {}))))

(deftest a-refresh-serves-caches-and-revalidates-with-the-etag
  (def body (json/encode (payload (raw-entry "live-served"))))
  (def [server seen url]
    (catalog-server (fn [req count]
                      (if (= (get-in req [:headers "if-none-match"]) `"e1"`)
                        {:status 304 :body ""}
                        {:status 200 :headers {"ETag" `"e1"`} :body body}))))
  (defer (:close server)
    (def dir (fresh-dir))
    (def cat (live/make dir :url url))
    (is= @["live-served"] (map |($ :id) (live/refresh cat online :force true)))
    (is= "live-served" ((models/find-model "live-served") :id))
    # The compiled rows of a provider the catalog carries are not served.
    (is (not (find |(and (= ($ :provider) :anthropic) (= ($ :id) "claude-fable-5")) models/catalog)))
    (def stored (json/decode (slurp (string dir "/" live/cache-file)) :string))
    (is= [url "public" `"e1"` (json/decode body :string)]
         [(stored "url") (stored "scope") (stored "etag") (stored "payload")])
    # Within the hour an unforced refresh does not fetch; a forced one
    # revalidates and keeps the models on a 304.
    (live/refresh cat online)
    (is= 1 (length seen))
    (is= @["live-served"] (map |($ :id) (live/refresh cat online :force true)))
    (is= [2 `"e1"`] [(length seen) (get-in (last seen) [:headers "if-none-match"])])
    # A new process serves the cache file offline.
    (def again (live/make dir :url url))
    (is= @["live-served"] (map |($ :id) (live/refresh again {"PI_OFFLINE" "1"})))
    (is= 2 (length seen))))

(deftest a-failed-refresh-keeps-the-last-good-catalog
  (def [server _ url]
    (catalog-server (fn [_ count]
                      (if (= count 1)
                        {:status 200 :body (json/encode (payload (raw-entry "good")))}
                        {:status 200 :body (json/encode (payload (raw-entry "x" {"provider" "nobody"})))}))))
  (defer (:close server)
    (def cat (live/make nil :url url))
    (live/refresh cat online :force true)
    (is= @["good"] (map |($ :id) (live/refresh cat online :force true)))))

(deftest refreshes-in-flight-are-coalesced
  (def hold (ev/chan))
  (def [server seen url]
    (catalog-server (fn [_ _] (ev/take hold) {:status 200 :body (json/encode (payload (raw-entry "once")))})))
  (defer (:close server)
    (def cat (live/make nil :url url))
    (def answers (ev/chan 2))
    (ev/go (fn [] (ev/give answers (live/refresh cat online :force true))))
    (ev/go (fn [] (ev/give answers (live/refresh cat online :force true))))
    # Both callers are waiting once the server holds the one request.
    (while (empty? seen) (ev/sleep 0.01))
    (ev/give hold true)
    (is= [@["once"] @["once"]] [(map |($ :id) (ev/take answers)) (map |($ :id) (ev/take answers))])
    (is= 1 (length seen))))

(deftest the-bundled-snapshot-joins-the-compiled-prime-inference-entries
  (def dir (fresh-dir))
  (def compiled-prime (filter |(= ($ :provider) :prime-inference) models/compiled))
  (spit (string dir "/" live/bundled-file)
        (json/encode (payload (raw-entry "bundled-1")
                              (raw-entry "bundled/prime" {"provider" "prime-inference" "api" "openai-completions"
                                                          "baseUrl" "https://api.pinference.ai/api/v1"})
                              (raw-entry "internal/secret" {"provider" "prime-inference" "api" "openai-completions"
                                                            "baseUrl" "https://api.pinference.ai/api/v1"}))))
  (is= @["bundled-1" "bundled/prime" ;(map |($ :id) compiled-prime)] (map |($ :id) (live/bundled dir)))
  (spit (string dir "/" live/bundled-file) "{\"not json")
  (is= nil (live/bundled dir))
  (is= "/opt/pa" (live/package-dir {"PI_PACKAGE_DIR" "/opt/pa"})))

(report)
