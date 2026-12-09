# The rules a session's live setting switches follow
# (pa_core::settings::switches): the queue modes and transport a switch
# persists, the scoped model list it accepts, and the model or thinking level
# a cycle lands on. Each daemon applies the result to its own session;
# nothing here writes.

(import ./settings :as settings)

(defn queue-mode
  ```The mode of set_steering_mode or set_follow_up_mode, or the refusal the
  switch (named `command`) answers.```
  [command mode]
  (if (index-of mode ["all" "one-at-a-time"])
    mode
    (errorf "%s requires mode \"all\" or \"one-at-a-time\"" command)))

(defn transport-setting
  "The setting set_transport persists for a transport: both websocket transports persist as websocket."
  [transport]
  (case transport
    "auto" "auto"
    "sse" "sse"
    "websocket" "web-socket"
    "websocket-cached" "web-socket"
    (errorf "unknown transport %v" transport)))

(defn scoped-models
  ```set_scoped_models's scopedModels: a list of entries that each name a model
  ({:model {:provider :id}}) and may pin a valid :thinkingLevel. Returns the
  list, or raises the switch's refusal.```
  [scoped]
  (unless (indexed? scoped) (error "set_scoped_models requires a scopedModels array"))
  (each entry scoped
    (def model (get entry :model))
    (unless (and (dictionary? model) (string? (model :provider)) (string? (model :id)))
      (error "set_scoped_models requires scopedModels entries with a model"))
    (when-let [level (get entry :thinkingLevel)]
      (unless (index-of level settings/thinking-levels)
        (error "Invalid thinking level: expected one of off, minimal, low, medium, high, xhigh, max"))))
  scoped)

(defn cycle-candidates
  ```The models cycle_model steps through, as [{:model :thinking-level}]: the
  scoped entries found among `available` (models with :provider and :id) when
  a scoped list is set, else every available model.```
  [scoped available]
  (if (empty? scoped)
    (map |{:model $} available)
    (seq [entry :in scoped
          :let [want (get entry :model)
                listed (find |(and (= (string ($ :provider)) (want :provider)) (= ($ :id) (want :id)))
                             available)]
          :when listed]
      {:model listed :thinking-level (get entry :thinkingLevel)})))

(defn next-candidate
  ```The candidate a cycle from the running model (`current`, [provider id])
  lands on in `direction` (:forward or :backward), counted from the first
  when the running model is not one; nil with fewer than two candidates.```
  [candidates current direction]
  (def n (length candidates))
  (when (> n 1)
    (def index (or (when current
                     (find-index |(and (= (string (get-in $ [:model :provider])) (current 0))
                                       (= (get-in $ [:model :id]) (current 1)))
                                 candidates))
                   0))
    (candidates (case direction
                  :forward (% (inc index) n)
                  :backward (% (+ index n -1) n)))))

(defn next-thinking-level
  "The level a cycle lands on: the one after `current` among `levels`, the first when it is not one; nil when there are none."
  [levels current]
  (if-let [i (index-of current levels)]
    (levels (% (inc i) (length levels)))
    (first levels)))
