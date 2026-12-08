# Provider-independent streaming of one model turn: each model's API names
# the provider module that speaks it (src/ai/providers/<name>.janet). The
# conversation and result shapes are in src/ai/turn.janet.

(import ./providers/anthropic :as anthropic)
(import ./providers/openai-chat :as openai-chat)
(import ./providers/openai-responses :as openai-responses)
(import ./providers/faux :as faux)

(def- by-api
  {"anthropic-messages" anthropic/stream-turn
   "openai-completions" openai-chat/stream-turn
   "openai-responses" openai-responses/stream-turn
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
