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
(import ./providers/faux :as faux)

(def- by-api
  {"anthropic-messages" anthropic/stream-turn
   "openai-completions" openai-chat/stream-turn
   "openai-responses" openai-responses/stream-turn
   "openai-codex-responses" openai-codex/stream-turn
   "azure-openai-responses" azure-responses/stream-turn
   "google-generative-ai" google/stream-turn
   "google-vertex" google/stream-turn
   "mistral-conversations" mistral/stream-turn
   "faux" faux/stream-turn})

(defn stream-turn
  ```Run one model turn. `request` is {:system s :messages [...] :max-tokens n}
  plus provider options (:thinking :cache-retention :system-prefix-len ...;
  :script for the faux model); `on-event` receives stream events.```
  [target request &opt on-event]
  (default on-event (fn [_] nil))
  (def api (get-in target [:model :api]))
  (def run (or (by-api api) (errorf "provider: no provider speaks the %v API (model %s)"
                                     api (get-in target [:model :id]))))
  (run target request on-event))
