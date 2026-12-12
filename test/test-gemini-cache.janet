# Gemini explicit context caching (pa-ai google_cache tests).
(use ./harness)
(import ../src/types :as types)
(import ../src/ai/providers :as providers)
(import ../src/ai/gemini-cache :as gemini-cache)
(import ../src/ai/models :as models)
(import ../src/std/http :as http)
(import ../src/std/json :as json)
(import ../src/engine/turn :as engine-turn)

(def cache-name "cachedContents/abc123")
# Each test registers its own model (the catalog keeps the first entry of an id).
(var model-id nil)
(var generate-path nil)

(def stop-sse
  (string "data: " (json/encode-string {:candidates [{:content {:role "model" :parts [{:text "ok"}]} :finishReason "STOP"}]
                                        :usageMetadata {:promptTokenCount 9000 :cachedContentTokenCount 8990 :candidatesTokenCount 1}})
          "\n\n"))

(defn serve
  ```A Gemini stand-in whose create answers [status body] `create` and whose
  generate answers `cached-generate` for a request naming the entry (an
  uncached generate always succeeds). Returns [server seen arrivals root]:
  each request as [method path cachedContent with-prefix]. With
  `create-gate`, the create answers once the gate is given a value.```
  [id create cached-generate &opt create-gate]
  (set model-id (string "gemini-2.5-flash-" id))
  (set generate-path (string "/v1beta/models/" model-id ":streamGenerateContent?alt=sse"))
  (def seen @[])
  (def arrivals (ev/chan 64))
  (def server
    (http/serve "127.0.0.1" 0
                (fn [req]
                  (def body (try (json/decode (req :body)) ([_] {})))
                  (def shape [(req :method) (req :target) (get body :cachedContent)
                              (truthy? (or (get body :systemInstruction) (get body :tools)))])
                  (array/push seen shape)
                  (ev/give arrivals shape)
                  (def [status text]
                    (cond
                      (= [(req :method) (req :target)] ["POST" "/v1beta/cachedContents"])
                      (do (when create-gate (ev/take create-gate)) create)
                      (and (= (req :target) generate-path) (get body :cachedContent) (not= cached-generate 200))
                      [cached-generate (json/encode-string {:error {:code cached-generate}})]
                      (= (req :target) generate-path) [200 stop-sse]
                      [200 "{}"]))
                  {:status status :headers {"Content-Type" "application/json"} :body text})))
  (def root (string "http://127.0.0.1:" (in (net/localname server) 1) "/v1beta"))
  (array/push gemini-cache/documented-roots root)
  (models/register {:id model-id :api "google-generative-ai" :provider :google
                    :base-url root :input ["text"] :context 1048576 :max-output 8192 :input-price 0 :output-price 0})
  [server seen arrivals root])

(def created [200 (json/encode-string {:name cache-name :model "models/gemini-2.5-flash"})])

(defn turn [session]
  # A system prompt past Gemini 2.5's 2,048-token floor.
  (providers/stream-turn (models/target (types/make-scope :cwd "/tmp") model-id :key "test-key")
                         {:session-id session :system (string/repeat "You are terse. " 800)
                          :messages [{:role :user :text "hi"}]}))

(def create-shape ["POST" "/v1beta/cachedContents" nil true])
(defn generate [cached with-prefix] ["POST" generate-path cached with-prefix])

(deftest a-second-turn-reuses-the-entry-without-the-prefix
  (def [server seen _ root] (serve "reuse" created 200))
  (defer (:close server)
    (is= ["ok" "ok"] [(get-in (turn "cache-reuse") [:message :text]) (get-in (turn "cache-reuse") [:message :text])])
    (gemini-cache/end-session "cache-reuse")
    (is= [create-shape (generate cache-name false) (generate cache-name false)] (tuple/slice seen 0 3))))

(deftest a-failed-create-falls-back-to-an-uncached-request-and-is-not-tried-again
  (def [server seen _ root] (serve "failed" [500 "{}"] 200))
  (defer (:close server)
    (turn "cache-failed")
    (turn "cache-failed")
    (is= @[create-shape (generate nil true) (generate nil true)] seen)))

(deftest a-refused-entry-retries-the-request-uncached-once
  (def [server seen arrivals root] (serve "refused" created 404))
  (defer (:close server)
    (is= "ok" (get-in (turn "cache-refused") [:message :text]))
    (turn "cache-refused")
    # The refused entry is deleted (off the turn's path, so in any order);
    # the next turn is not cached again.
    (is= @[create-shape (generate cache-name false) (generate nil true) (generate nil true)]
         (filter |(not= "DELETE" (first $)) seen))
    (is= ["DELETE" (string "/v1beta/" cache-name) nil false]
         (ev/with-deadline 10
           (var got nil)
           (while (not= "DELETE" (get got 0)) (set got (ev/take arrivals)))
           got))))

(deftest the-session-end-deletes-the-entry
  (def [server seen arrivals root] (serve "end" created 200))
  (defer (:close server)
    (turn "cache-end")
    (each _ (range 2) (ev/take arrivals))
    (gemini-cache/end-session "cache-end")
    (is= ["DELETE" (string "/v1beta/" cache-name) nil false] (ev/with-deadline 10 (ev/take arrivals)))))

(deftest an-entry-made-after-the-session-ended-is-deleted
  (def gate (ev/chan 1))
  (def [server seen arrivals root] (serve "late" created 200 gate))
  (defer (:close server)
    (def done (ev/chan 1))
    (ev/go (fn [] (ev/give done (get-in (turn "cache-late") [:message :text]))))
    (is= create-shape (ev/with-deadline 10 (ev/take arrivals)))
    # The session ends while its create is still being answered.
    (gemini-cache/end-session "cache-late")
    (ev/give gate true)
    (is= "ok" (ev/with-deadline 10 (ev/take done)))
    (is= ["DELETE" (string "/v1beta/" cache-name) nil false]
         (ev/with-deadline 10
           (var got nil)
           (while (not= "DELETE" (get got 0)) (set got (ev/take arrivals)))
           got))))

(deftest a-session-with-explicit-caching-off-sends-every-request-uncached
  # `geminiExplicitCache: false` (pa-core engine.rs: options.explicit_cache).
  (def [server seen _ root] (serve "off" created 200))
  (defer (:close server)
    (def target (engine-turn/session-target @{:scope (types/make-scope :cwd "/tmp" :env {"GEMINI_API_KEY" "test-key"})
                                              :model-id model-id :gemini-explicit-cache false}))
    (def request {:session-id "cache-off" :system (string/repeat "You are terse. " 800)
                  :messages [{:role :user :text "hi"}]})
    (is= ["ok" "ok"] [(get-in (providers/stream-turn target request) [:message :text])
                      (get-in (providers/stream-turn target request) [:message :text])])
    (is= @[(generate nil true) (generate nil true)] seen)))

(report)
