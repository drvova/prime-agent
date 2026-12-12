# Provider-independent streaming of one model turn: each model's API names
# the provider module that speaks it (src/ai/providers/<name>.janet). The
# conversation and result shapes are in src/ai/turn.janet.

(import ./providers/anthropic :as anthropic)
(import ./providers/openai-chat :as openai-chat)
(import ./providers/openai-responses :as openai-responses)
(import ./providers/openai-codex :as openai-codex)
(import ./providers/azure-responses :as azure-responses)
(import ./providers/google :as google)
(import ./providers/mistral :as mistral)
(import ./providers/bedrock :as bedrock)
(import ./providers/faux :as faux)
(import ./admission :as admission)
(import ./responses-websocket :as responses-websocket)

(def- by-api
  {"anthropic-messages" anthropic/stream-turn
   "openai-completions" openai-chat/stream-turn
   "openai-responses" openai-responses/stream-turn
   "openai-codex-responses" openai-codex/stream-turn
   "azure-openai-responses" azure-responses/stream-turn
   "google-generative-ai" google/stream-turn
   "google-vertex" google/stream-turn
   "mistral-conversations" mistral/stream-turn
   "bedrock-converse-stream" bedrock/stream-turn
   "faux" faux/stream-turn})

(defn stream-turn
  ```Run one model turn. `request` is {:system s :messages [...] :max-tokens n}
  plus provider options (:thinking :cache-retention :system-prefix-len ...;
  :script for the faux model; :priority, the request's admission class);
  `on-event` receives stream events. Every network provider's request
  waits for its admission permit (ai/admission); the scripted faux model
  is not paced. A provider without the Responses websocket mode counts
  its request's transport choice here (the others count their own).```
  [target request &opt on-event]
  (default on-event (fn [_] nil))
  (def api (get-in target [:model :api]))
  (def run (or (by-api api) (errorf "provider: no provider speaks the %v API (model %s)"
                                     api (get-in target [:model :id]))))
  (unless (index-of api ["openai-responses" "openai-codex-responses"])
    (responses-websocket/plan (request :session-id) (or (request :transport) :auto)
                              :has-session (truthy? (request :session-id))))
  (if (= api "faux")
    (run target request on-event)
    (admission/admitted target request on-event run)))

(defn native-compaction?
  ```Whether `model`'s provider serves a compaction of its own (the
  Responses compact endpoint, `openai-responses/native-compaction?`).```
  [model]
  (and (= (model :api) "openai-responses") (openai-responses/native-compaction? model)))

(defn compact-native
  ```The provider's own compaction of `messages` (see
  `openai-responses/compact`): {:native :usage :cost}, or raises why it
  wrote nothing usable.```
  [target system messages request]
  (unless (native-compaction? (target :model))
    (errorf "native compaction: %s serves none for %s" (get-in target [:model :provider]) (get-in target [:model :id])))
  (openai-responses/compact target system messages request))
