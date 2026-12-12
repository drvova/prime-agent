# The Responses compact endpoint: provider-native compaction
# (pa-ai openai_responses_compact tests, native_compaction).
(use ./harness)
(import ./provider_fixtures :as fx)
(import ../src/types :as types)
(import ../src/agent :as agent)
(import ../src/engine/turn :as engine-turn)
(import ../src/ai/providers :as providers)
(import ../src/ai/providers/openai-responses :as responses)
(import ../src/ai/models :as models)
(import ../src/std/http :as http)
(import ../src/std/json :as json)
(import ../src/log :as log)
(import ../src/session :as session)

(def compacted-output
  [{:type "message" :role "user" :content [{:type "input_text" :text "Plan the recipe app."}]}
   {:type "compaction" :id "cmp_1" :encrypted_content "gAAAAABopaque"}])

(def compact-reply
  {:id "resp_1" :object "response.compaction" :output compacted-output
   :usage {:input_tokens 1200 :input_tokens_details {:cached_tokens 200} :output_tokens 300 :total_tokens 1500}})

(defn model [id provider base]
  {:id id :api "openai-responses" :provider provider :base-url base :reasoning true :input ["text"]
   :input-price 1.25 :output-price 10 :cache-read-price 0.125 :context 400000 :max-output 128000})

(deftest the-documented-families-on-openai-support-it
  (is= [true true false false true false]
       [(providers/native-compaction? (model "gpt-5.5" :openai "http://localhost"))
        (providers/native-compaction? (model "o3" :openai "http://localhost"))
        (providers/native-compaction? (model "gpt-4o" :openai "http://localhost"))
        # The endpoint is documented for OpenAI's API only.
        (providers/native-compaction? (model "gpt-5.5" :opencode "http://localhost"))
        # A catalog's compat flag overrides the families either way.
        (providers/native-compaction? (merge (model "gpt-4o" :opencode "http://localhost") {:compat {:supportsNativeCompaction true}}))
        (providers/native-compaction? (merge (model "gpt-5.5" :openai "http://localhost") {:compat {:supportsNativeCompaction false}}))]))

(defn json-server [status reply]
  (fx/sse-server (json/encode-string reply) status {"Content-Type" "application/json"}))

(deftest a-compact-request-sends-the-conversation-and-keeps-the-output-items
  (def [server seen base] (json-server 200 compact-reply))
  (defer (:close server)
    (def target {:model (model "gpt-5.5" :openai base) :base base :key "sk-test" :env {}})
    (def out (responses/compact target "You are a coding agent." [{:role :user :text "Plan the recipe app."}]
                                {:session-id "session-1"}))
    (def sent (first seen))
    (is= ["POST" "/responses/compact" "Bearer sk-test"]
         [(sent :method) (sent :target) (get-in sent [:headers "authorization"])])
    (is= {:model "gpt-5.5" :instructions "You are a coding agent." :prompt_cache_key "session-1"
          :input [{:role "user" :content [{:type "input_text" :text "Plan the recipe app."}]}]}
         (json/decode (sent :body)))
    (is= {:format "openai-responses-compact" :provider "openai" :api "openai-responses" :model "gpt-5.5"
          :payload compacted-output}
         (out :native))
    (is= {:input 1000 :cache-read 200 :output 300 :cache-write 0} (out :usage))))

(deftest a-reply-without-a-compaction-item-fails
  (each [status reply why] [[200 {:object "response.compaction" :output [] :usage {}} "holds no compaction item"]
                            [400 {:error {:message "bad input"}} "HTTP 400: bad input"]]
    (def [server _ base] (json-server status reply))
    (defer (:close server)
      (throws (responses/compact {:model (model "gpt-5.5" :openai base) :base base :key "k" :env {}}
                                 nil [{:role :user :text "hi"}] {})
              why))))

(def summary
  {:role :user :text "<summary>our readable summary</summary>" :compaction true
   :native {:format "openai-responses-compact" :provider "openai" :api "openai-responses" :model "gpt-5.5"
            :payload compacted-output :companion "## Files read\n- app.rs"}})

(deftest later-input-starts-with-the-output-items-for-the-model-that-wrote-them
  (def input (responses/convert-messages "system" [summary {:role :user :text "Now the Ingredient fields."}]
                                         (model "gpt-5.5" :openai "http://localhost")))
  (is= [{:role "developer" :content "system"} ;compacted-output
        {:role "user" :content [{:type "input_text" :text "## Files read\n- app.rs"}]}
        {:role "user" :content [{:type "input_text" :text "Now the Ingredient fields."}]}]
       (tuple/slice input))
  # Another model reads the readable summary instead.
  (def other (json/encode-string (responses/convert-messages "system" [summary] (model "gpt-5.6" :openai "http://localhost"))))
  (is (and (string/find "our readable summary" other) (not (string/find "gAAAAABopaque" other)))))

(deftest a-session-compaction-keeps-the-providers-own-beside-its-summary
  (def summary-stream (fx/data-lines (map json/encode-string
                                          [{:type "response.output_text.delta" :delta "OUR-SUMMARY"}
                                           {:type "response.completed" :response {:status "completed"}}])))
  (def seen @[])
  (def server (http/serve "127.0.0.1" 0
                          (fn [req] (array/push seen (req :target))
                            (if (= (req :target) "/responses/compact")
                              {:status 200 :headers {"Content-Type" "application/json"} :body (json/encode-string compact-reply)}
                              {:status 200 :headers {"Content-Type" "text/event-stream"} :body summary-stream}))))
  (def tmp (string "/tmp/pa-native-compaction-" (os/time) "-" (math/floor (* 1e6 (math/random)))))
  (os/mkdir tmp)
  (defer (do (:close server) (os/execute ["rm" "-rf" tmp] :p))
    (def base (string "http://127.0.0.1:" (in (net/localname server) 1)))
    (models/register (model "gpt-5.5-native-test" :openai base))
    (def s (agent/open-session {:scope (types/make-scope :cwd tmp :env {"OPENAI_API_KEY" "sk-test"})
                                :model "gpt-5.5-native-test" :compact-keep-tokens 1}))
    (defer (agent/close-session s)
      (array/concat (s :messages) [{:role :user :text "Plan the recipe app."} {:role :assistant :text "ok" :calls []}
                                   {:role :user :text "next"}])
      (engine-turn/compact s)
      (def head (get-in s [:messages 0]))
      (is= [true "openai-responses-compact" compacted-output]
           [(truthy? (string/find "OUR-SUMMARY" (head :text))) (get-in head [:native :format]) (get-in head [:native :payload])])
      (is= @["/responses" "/responses/compact"] (sort (array ;seen))))))

(deftest a-reopened-session-replays-the-providers-own-compaction
  # pa-types CompactionEntry::native: the payload is kept on the compaction
  # row, so the session's next lifetime still replays it to that model.
  (def summary-stream (fx/data-lines (map json/encode-string
                                          [{:type "response.output_text.delta" :delta "OUR-SUMMARY"}
                                           {:type "response.completed" :response {:status "completed"}}])))
  (def server (http/serve "127.0.0.1" 0
                          (fn [req]
                            (if (= (req :target) "/responses/compact")
                              {:status 200 :headers {"Content-Type" "application/json"} :body (json/encode-string compact-reply)}
                              {:status 200 :headers {"Content-Type" "text/event-stream"} :body summary-stream}))))
  (def tmp (string "/tmp/pa-native-reopen-" (os/time) "-" (math/floor (* 1e6 (math/random)))))
  (os/mkdir tmp)
  (os/mkdir (string tmp "/agent"))
  (defer (do (:close server) (os/execute ["rm" "-rf" tmp] :p))
    (def dir (string tmp "/agent"))
    (def st (log/open (string dir "/agent.wal")))
    (def base (string "http://127.0.0.1:" (in (net/localname server) 1)))
    (models/register (model "gpt-5.5-native-reopen" :openai base))
    (def opts {:dir dir :cwd tmp :env {"OPENAI_API_KEY" "sk-test" "HOME" tmp} :compact-keep-tokens 1})
    (def s (session/open st "n1" (merge opts {:create true :model "gpt-5.5-native-reopen"})))
    (array/concat (s :messages) [{:role :user :text "Plan the recipe app."} {:role :assistant :text "ok" :calls []}
                                 {:role :user :text "next"}])
    (engine-turn/compact s)
    (session/save-new-messages st s)
    (def before (get-in s [:messages 0 :native]))
    (session/close s)
    (def s2 (session/open st "n1" opts))
    (defer (session/close s2)
      (is= before (get-in s2 [:messages 0 :native]))
      (is= compacted-output (get-in s2 [:messages 0 :native :payload])))))

(report)
