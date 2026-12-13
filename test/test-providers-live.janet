# Live provider tests, behind an env flag: with PRIME_AGENT_LIVE_PROVIDERS
# set ("1" for every provider whose key the environment holds, or a comma
# list of provider ids), each provider streams one short real turn through
# its Janet parser. Without the flag nothing is sent and the file is skipped.
# PRIME_AGENT_LIVE_MODEL_<PROVIDER> (upper case, `-` as `_`) picks the model;
# otherwise the provider's cheapest catalog model on an API this build speaks.
(use ./harness)
(import ../src/types :as types)
(import ../src/ai/models :as models)
(import ../src/ai/providers :as providers)

(def flag (os/getenv "PRIME_AGENT_LIVE_PROVIDERS"))
(def env (os/environ))
# Every API src/ai/providers.janet streams but the faux one.
(def spoken ["anthropic-messages" "openai-completions" "openai-responses" "openai-codex-responses"
             "azure-openai-responses" "google-generative-ai" "google-vertex" "mistral-conversations"
             "bedrock-converse-stream"])

(defn- model-var [provider]
  (string "PRIME_AGENT_LIVE_MODEL_" (string/replace-all "-" "_" (string/ascii-upper (string provider)))))

(defn- live-model
  "The model a live test of `provider` runs: the named one, else its cheapest spoken one."
  [provider]
  (if-let [id (env (model-var provider))]
    (models/find-model id)
    (first (sort-by |(get $ :input-price 0)
                    (filter |(and (= ($ :provider) provider) (index-of ($ :api) spoken)) models/catalog)))))

(def scope (types/make-scope :cwd (os/cwd) :env env))

(if (or (nil? flag) (empty? flag))
  (print "  skip live provider tests (set PRIME_AGENT_LIVE_PROVIDERS to run them)")
  (let [wanted (unless (= flag "1") (map keyword (string/split "," flag)))
        keyed (distinct (seq [m :in models/catalog
                              :when (and (index-of (m :api) spoken) (models/env-key scope (m :provider))
                                         (or (nil? wanted) (index-of (m :provider) wanted)))]
                          (m :provider)))]
    (when (empty? keyed) (print "  skip live provider tests: no provider's key is in the environment"))
    (each provider keyed
      (deftest (string "live-" provider "-streams-a-short-turn")
        (def m (live-model provider))
        (def r (providers/stream-turn (models/target scope (m :id))
                                      {:system "Answer with one word."
                                       :messages [{:role :user :text "Reply with the word pong."}]
                                       :max-tokens 64}))
        (is (not (empty? (get-in r [:message :text] ""))) (string/format "%s answered no text: %q" (m :id) r))
        (is (pos? (get-in r [:usage :input] 0)) (string/format "%s reported no input tokens: %q" (m :id) (r :usage)))))))

(report)
