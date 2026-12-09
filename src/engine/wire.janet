# The one session-event builder: the wire payloads a daemon publishes for a
# session's turns, built from the engine's events (pa-core
# session_engine/wire_events). A daemon calls a session's builder for each
# engine event and publishes what it returns; it never builds a payload of
# its own.
#
# The live context-usage estimate is not an event of its own on the wire: it
# rides the next streamed text, as each flushed message update carries the
# estimate in the Rust engine.

(defn- context-usage-wire [u]
  {:tokens (u :tokens) :contextWindow (u :context-window) :percent (u :percent)})

(defn make-builder
  ```A session's builder: a function from an engine event to its wire
  payload, or nil for an event that only updates the builder's state.```
  []
  (var usage nil)
  (fn [e]
    (case (e :type)
      :text (if usage
              {:type "text" :delta (e :delta) :contextUsage (context-usage-wire usage)}
              {:type "text" :delta (e :delta)})
      :call {:type "call" :id (e :id) :code (e :code)}
      :result {:type "result" :id (e :id) :status (string (get-in e [:result :status]))
               :value (get-in e [:result :value]) :error (get-in e [:result :error])
               :output (get-in e [:result :output])
               # What attach-image loaded rides the result, for the TUI to draw.
               :images (when-let [xs (get-in e [:result :images])]
                         (map |{:mimeType ($ :mime) :data ($ :data)} xs))}
      :notify {:type "notify" :text (e :text) :ping (e :ping)}
      :compaction {:type "compaction" :phase (string (e :phase)) :replaced (e :replaced)}
      :retry {:type "retry" :attempt (e :attempt) :delay (e :delay) :error (e :error)}
      :retry-end {:type "retry_end" :success (e :success) :attempt (e :attempt) :error (e :error)}
      :todo-update {:type "todo_update" :items (e :items)}
      :context-edit {:type "context_edit" :edit (e :edit)}
      :context-usage (do (set usage e) nil)
      # A settled request's usage is the run's metrics, not a wire event.
      :model-request nil
      {:type (string (e :type))})))
