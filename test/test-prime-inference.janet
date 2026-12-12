# The prime-inference live model list (pa-models prime_inference.rs tests):
# parsing, reasoning controls, the build over the compiled templates and its
# coverage gate, the scoped cache, and the picker's refresh on the runtime.
(use ./harness)
(import ../src/ai/prime-inference :as pi)
(import ../src/ai/models :as models)
(import ../src/std/http :as http)
(import ../src/std/json :as json)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/bus :as bus)
(import ../src/runtime/rpc :as rpc)
(import ../src/types :as types)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-prime-inference-" (os/time) "-" (math/floor (* 1000 (os/clock)))))
(os/mkdir tmp)
(var n 0)
(defn fresh-dir [] (++ n) (def d (string tmp "/d" n)) (os/mkdir d) d)

(def templates (filter |(= ($ :provider) :prime-inference) models/compiled))

(defn wire-entry [id input output &opt fields]
  (merge {"id" id "display_name" id
          "pricing" {"input_usd_per_mtok" input "output_usd_per_mtok" output}
          "specs" {"context_window" 200000 "max_output_tokens" 32768 "supports_reasoning" true
                   "modalities" {"input" ["text" "image"] "output" ["text"]}}}
         (or fields {})))

(defn payload [ids &opt price] {"data" (map |(wire-entry $ (or price 1) 2) ids)})

(deftest private-ids-and-scope-keys
  (is= @[true true true false] (map pi/private-id? ["internal/foo" "DEV/bar" "x:y" "anthropic/claude-fable-5"]))
  (def a (pi/scope-key "key-a" "team-1"))
  (is= [false false 64] [(= a (pi/scope-key "key-b" "team-1")) (= a (pi/scope-key "key-a" "team-2")) (length a)]))

(deftest parse-filters-tool-less-routes-and-drops-bad-entries
  (is= @["z-ai/glm-5.3" "qwen/qwen3.8-max"]
       (map |($ :id) (pi/parse {"data" [(wire-entry "z-ai/glm-5.3" 1 2 {"supported_parameters" ["max_tokens" "tools"]})
                                        (wire-entry "meta/llama" 1 2 {"supported_parameters" ["max_tokens" "top_p"]})
                                        (wire-entry "qwen/qwen3.8-max" 1 4)
                                        (wire-entry "openai/gpt-5.6" 1 2 {"specs" :null})]})))
  (throws (pi/parse {"data" [(wire-entry "good" 1 2) {"id" "no-pricing"}
                             {"id" "good" "pricing" {"input_usd_per_mtok" 1 "output_usd_per_mtok" 1}}]})
          "Duplicate Prime Inference model good")
  (is= 1 (length (pi/parse {"data" [(wire-entry "good" 1 2) {"id" "no-pricing"}
                                    {"id" "" "pricing" {"input_usd_per_mtok" 1 "output_usd_per_mtok" 1}}]})))
  (throws (pi/parse {"data" []}) "Prime Inference model catalog is empty")
  (is= @[] (pi/parse {"data" []} true))
  (throws (pi/parse {}) "Invalid Prime Inference model catalog"))

(deftest live-reasoning-declarations-are-sanitized
  (is= {:id "z-ai/glm-5.3" :name "GLM 5.3" :input 1.4 :output 4.4
        :supported-parameters @["max_tokens" "reasoning" "reasoning_effort" "tools"]
        :reasoning-efforts @["low" "high" "max"] :reasoning-mandatory true}
       (first (pi/parse {"data" [{"id" "z-ai/glm-5.3" "display_name" "GLM\x01 5.3"
                                  "pricing" {"input_usd_per_mtok" 1.4 "output_usd_per_mtok" 4.4}
                                  "supported_parameters" ["max_tokens" "reasoning" "reasoning_effort" "tools" 42 :null]
                                  "reasoning" {"supported_efforts" ["low" "high" "max" "high" :null] "mandatory" true}}]}))))

(deftest declared-route-shapes-map-onto-reasoning-controls
  (defn c [supported efforts mandatory]
    (pi/controls {:supported-parameters supported :reasoning-efforts efforts :reasoning-mandatory mandatory}))
  (is= [{:supports-effort true
         :levels {:off :null :minimal :null :low "low" :medium :null :high "high" :xhigh :null :max "max"}}
        {:supports-effort true
         :levels {:off "none" :minimal :null :low :null :medium :null :high "high" :xhigh "xhigh" :max :null}}
        {:supports-effort false :format "openrouter"
         :levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}}
        {:supports-effort false :format "openrouter"
         :levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}}
        {:supports-effort false}
        nil]
       [(c ["reasoning" "reasoning_effort"] ["low" "high" "max"] true)
        (c ["reasoning" "reasoning_effort"] ["xhigh" "high"] nil)
        (c ["reasoning"] nil nil)
        (c ["reasoning"] ["high"] nil)
        (c ["max_tokens"] nil nil)
        (c nil nil nil)]))

(deftest the-build-gates-on-coverage-and-needs-specs-without-a-template
  (def ids (map |($ :id) templates))
  (def built (pi/build templates (pi/parse (payload (take 60 ids))) false))
  (is= [60 true] [(length built) (all |(= ($ :provider) :prime-inference) built)])
  (is= nil (pi/build templates (pi/parse (payload (take 5 ids))) false))
  (is= @[] (pi/build templates (pi/parse {"data" [{"id" "brand/new-model"
                                                    "pricing" {"input_usd_per_mtok" 1 "output_usd_per_mtok" 1}}]})
                     false 0)))

(deftest a-live-only-anthropic-route-gets-cache-economics
  (def [only] (pi/build templates (pi/parse {"data" [(wire-entry "anthropic/live-only-model" 2 4
                                                                 {"serving" "gateway"})]})
                        false 0))
  (is= {:id "anthropic/live-only-model" :name "anthropic/live-only-model" :api "openai-completions"
        :provider :prime-inference :base-url pi/base-url :reasoning true :input ["text" "image"]
        :input-price 2 :output-price 4 :cache-read-price 0.2 :cache-write-price 2.5
        :context 200000 :max-output 32768 :serving "gateway"
        :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false
                 :maxTokensField "max_tokens" :supportsStrictMode false :cacheControlFormat "anthropic"}}
       only))

(defn models-server
  ```A `/models` endpoint answering `answer` (a function of the request and
  the call count); records each request.```
  [answer]
  (def seen @[])
  (def server (http/serve "127.0.0.1" 0 (fn [req] (array/push seen req) (answer req (length seen)))))
  [server seen (string "http://127.0.0.1:" (in (net/localname server) 1) "/models")])

(def online {"PI_OFFLINE" "0"})
(def live-ids (map |($ :id) (take 60 templates)))

(deftest the-list-is-cached-per-scope-and-a-refusal-drops-it
  (def [server seen url]
    (models-server (fn [req count]
                     (if (= count 3)
                       {:status 401 :body "revoked"}
                       {:status 200 :body (json/encode (payload live-ids 7))}))))
  (defer (do (:close server) (models/set-prime-inference nil))
    (def dir (fresh-dir))
    (def list (pi/make dir :url url))
    (def creds {:api-key "k1" :team-id "t1"})
    (is= 60 (length (pi/refresh list creds online :force true)))
    (is= [7 "Bearer k1" "t1"]
         [((models/find-model (string "prime-inference/" (first live-ids))) :input-price)
          (get-in seen [0 :headers "authorization"]) (get-in seen [0 :headers "x-prime-team-id"])])
    # Another process serves the scope's cache offline, and only to that scope.
    (is= 60 (length (pi/refresh (pi/make dir :url url) creds {"PI_OFFLINE" "1"})))
    (is= nil (pi/refresh (pi/make dir :url url) {:api-key "k1" :team-id "t2"} {"PI_OFFLINE" "1"}))
    # Unforced within the hour: no fetch. Another scope fetches its own.
    (pi/refresh list creds online)
    (is= 1 (length seen))
    (pi/refresh list {:api-key "k2"} online)
    (is= [2 "Bearer k2" nil] [(length seen) (get-in seen [1 :headers "authorization"])
                              (get-in seen [1 :headers "x-prime-team-id"])])
    # A 401 drops the scope's snapshot: the compiled rows serve again.
    (is= nil (pi/refresh list {:api-key "k2"} online :force true))
    (is= [false ((first templates) :input-price)]
         [(truthy? (os/stat (string dir "/" pi/cache-file)))
          ((models/find-model (string "prime-inference/" (first live-ids))) :input-price)])))

(deftest opening-the-picker-refreshes-the-list-in-the-background
  (def hold (ev/chan))
  (def [server seen url]
    (models-server (fn [_ _] (ev/take hold) {:status 200 :body (json/encode (payload live-ids 9))})))
  # The public catalog answers nothing usable.
  (def public (http/serve "127.0.0.1" 0 (fn [_] {:status 404 :body "no"})))
  (def dir (fresh-dir))
  (spit (string dir "/settings.json")
        (json/encode {:catalogUrl (string "http://127.0.0.1:" (in (net/localname public) 1) "/c")}))
  (def rt (runtime/make-runtime dir :launch-env online))
  (put rt :prime-inference (pi/make dir :url url))
  (def told (bus/subscribe (rt :bus) "runtime/models"))
  (defn call [method params]
    (def r (rpc/dispatch rt (rpc/make-conn (fn [_] nil)) {:id 1 :method method :params params}))
    (when (r :error) (error (r :error)))
    (r :result))
  (defer (do (runtime/shutdown rt) (:close server) (:close public) (models/set-prime-inference nil))
    (def sid ((call "session.create" {:cwd dir :model "faux" :script [] :env {"PRIME_API_KEY" "k1"}}) :id))
    (defn price [answer]
      (get-in (find |(and (= ($ :provider) "prime-inference") (= ($ :id) (first live-ids))) (answer :models)) [:cost :input]))
    # The picker is answered from memory while the list's server holds the fetch.
    (def first-answer (call "session.model_catalog" {:id sid}))
    (while (empty? seen) (ev/sleep 0.01))
    (is (not= 9 (price first-answer)))
    # A second open while the first runs is queued, not a second fetch.
    (call "session.model_catalog" {:id sid})
    (ev/give hold true)
    (is= "runtime/models" ((ev/take (told :chan)) :topic))
    (is= ["Bearer k1" 9] [(get-in seen [0 :headers "authorization"]) (price (call "session.model_catalog" {:id sid}))])
    (while ((rt :catalog-gate) :in-flight) (ev/sleep 0.01))
    (is= 1 (length seen))))

(deftest a-sign-in-forces-the-refresh-the-hour-would-skip
  (def [server seen url] (models-server (fn [_ _] {:status 200 :body (json/encode (payload live-ids 9))})))
  (def public (http/serve "127.0.0.1" 0 (fn [_] {:status 404 :body "no"})))
  (def dir (fresh-dir))
  (spit (string dir "/settings.json")
        (json/encode {:catalogUrl (string "http://127.0.0.1:" (in (net/localname public) 1) "/c")}))
  (def rt (runtime/make-runtime dir :launch-env online))
  (put rt :prime-inference (pi/make dir :url url))
  (def auth-file (string dir "/auth.json"))
  (def scope (types/make-scope :cwd dir :env online))
  (defn cycle [auth]
    (spit auth-file (json/encode auth))
    (runtime/arm-catalog rt scope auth-file)
    (while ((rt :catalog-gate) :in-flight) (ev/sleep 0.01))
    (length seen))
  (defer (do (runtime/shutdown rt) (:close server) (:close public) (models/set-prime-inference nil))
    (while ((rt :catalog-gate) :in-flight) (ev/sleep 0.01))
    (def signed-in {"prime-inference" {"type" "api_key" "key" "k1"}})
    # Signed in, again within the hour, signed out, signed in again.
    (is= [1 1 1 2] [(cycle signed-in) (cycle signed-in) (cycle {}) (cycle signed-in)])))

(deftest the-daemon-refreshes-the-list-each-hour
  # pa-core spawn_hourly_refresh: the runtime re-arms the catalog on its
  # period (here 0.1 s for the test) with the agent dir's credentials.
  (def [server seen url] (models-server (fn [_ _] {:status 200 :body (json/encode (payload live-ids 9))})))
  (def public (http/serve "127.0.0.1" 0 (fn [_] {:status 404 :body "no"})))
  (def dir (fresh-dir))
  (spit (string dir "/settings.json")
        (json/encode {:catalogUrl (string "http://127.0.0.1:" (in (net/localname public) 1) "/c")}))
  (def rt (runtime/make-runtime dir :launch-env online :catalog-interval-ms 100))
  (put rt :prime-inference (pi/make dir :url url :interval-ms 100))
  # Signed in once the list reaches only the loopback server.
  (spit (string dir "/auth.json") (json/encode {"prime-inference" {"type" "api_key" "key" "k1"}}))
  (defer (do (runtime/shutdown rt) (:close server) (:close public) (models/set-prime-inference nil))
    (while (< (length seen) 2) (ev/sleep 0.01))
    (is= ["Bearer k1" "Bearer k1"] [(get-in seen [0 :headers "authorization"]) (get-in seen [1 :headers "authorization"])])))

(os/execute ["rm" "-rf" tmp] :p)
(report)
