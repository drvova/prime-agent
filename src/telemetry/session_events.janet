# A session's adoption events, as the runtime emits them (`pa-core`
# `session_engine/telemetry`, `classify`): `agent started` when a session
# is created, `agent run completed` once per run, and at its end the
# capability events around `agent session ended`. Categories and counts
# only: a model id becomes its family, a provider its category, and a
# session id the uuid the catalog requires (a Janet id that is not one is
# hashed into one, so the event carries no more than the id did).

(import ../std/sha256 :as sha256)
(import ./catalog :as catalog)
(import ./install_id :as install-id)

(defn session-uuid
  "The session id as a uuid: itself when it is one, else a uuid derived from its hash."
  [id]
  (if (catalog/uuid? id)
    id
    (let [h (sha256/digest (string id))]
      (string (string/slice h 0 8) "-" (string/slice h 8 12) "-8" (string/slice h 13 16) "-"
              "8" (string/slice h 17 20) "-" (string/slice h 20 32)))))

(def- provider-categories ["anthropic" "openai" "google" "prime" "openrouter" "bedrock" "vertex" "mistral" "groq" "xai"])
(def- model-categories ["claude" "gpt" "o1" "o3" "o4" "gemini" "glm" "kimi" "qwen" "deepseek" "llama" "mistral"])

(defn provider-category
  "A provider id's category: the first known category its name contains, else custom (unknown without one)."
  [provider]
  (if (nil? provider)
    "unknown"
    (let [p (string/ascii-lower (string provider))] (or (find |(string/find $ p) provider-categories) "custom"))))

(defn model-category
  "A model id's family: the first known family its name contains, else custom."
  [model]
  (def m (string/ascii-lower (string (or model ""))))
  (or (find |(string/find $ m) model-categories) "custom"))

(defn stop-reason
  "A turn's stop as the catalog's stop reason."
  [stop]
  (case (keyword stop)
    :stop "stop" :answered "stop" :end-turn "stop" :tool-use "toolUse" :length "length" :error "error" :aborted "aborted"
    "unknown"))

(defn run-completed
  ```The `agent run completed` properties of one run of session `id`: its
  outcome ("success", "error" or "aborted"), how long it took, the trigger
  (the task kind), for a finished run its steps and stop reason, and the
  run's harness metrics (`telemetry/run_metrics` `finish`).```
  [id &named outcome duration-ms kind model provider steps stop metrics]
  (def props (merge (or metrics {})
                    {:session_id (session-uuid id) :outcome outcome :duration_ms (math/round duration-ms)
                     :run_id (install-id/uuid-v4)
                     :trigger (if (= kind "prompt") "prompt" "continuation")
                     :terminal_outcome (case outcome "success" "success" "aborted" "cancelled" "error")
                     :model_category (model-category model)
                     :provider_category (provider-category provider)}))
  (when steps (put props :turn_count steps))
  (put props :stop_reason (cond stop (stop-reason stop)
                                (= outcome "aborted") "aborted"
                                (= outcome "error") "error"
                                "unknown"))
  (table/to-struct props))
