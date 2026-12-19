# Connects the shared protocol layer to a transport (http-stream by default):
# (transport http-request on-chunk) -> {:status n :error s? :cancelled bool?}.
# Every outcome is an assistant message; failures keep any partial content.

# One HTTP transfer driven from the calling fiber: the native side (transport.odin)
# enforces every policy and limit and never blocks, so other fibers run while this
# one waits; an idle transfer sleeps until its sockets have activity (native/http-wait).
# request is a request for native/http-open (policy violations raise), or a transfer it
# opened. on-chunk sees (status bytes) per arrival; returning :cancel aborts, as does
# cancel ({:cancelled true}, one turn's cancel), and :stop ends the transfer early as
# settled. on-head, when given, sees (status headers) once, when the response's first
# bytes arrive or it ends without them (not after a transport error). until (os/clock
# :monotonic) bounds the whole transfer. The outcome: {:status n :headers {name value}
# :error s? :cancelled bool? :timeout bool? :stopped bool?}; headers are the native
# allowlist's (transport.odin RESPONSE_HEADERS).
(defn http-stream [request on-chunk &opt cancel &named until on-head]
  (def id (if (number? request) request (native/http-open request)))
  (defer (native/http-close id)
    (var outcome nil)
    (var headers {})
    (var headed false)
    (while (nil? outcome)
      (def r (native/http-read id))
      (def data (r :data))
      (when (r :headers) (set headers (r :headers)))
      (defn settled [& fields] (set outcome (struct :status (r :status) :headers headers ;fields)))
      (cond
        (and cancel (cancel :cancelled)) (settled :error "cancelled" :cancelled true)
        (and until (>= (os/clock :monotonic) until)) (settled :error "timed out" :timeout true)
        (do
          (when (and on-head (not headed) (or (r :done) (not (empty? data))) (not (r :error)))
            (set headed true)
            (on-head (r :status) headers))
          (def verdict (unless (empty? data) (on-chunk (r :status) data)))
          (cond
            (= :cancel verdict) (settled :error "cancelled" :cancelled true)
            (= :stop verdict) (settled :stopped true)
            (r :done) (settled :error (r :error) :cancelled (r :cancelled))
            (empty? data) (native/http-wait id)
            (ev/sleep 0)))))
    outcome))

(def- max-error-body 65536)

(defn- failed [message stop failure]
  (merge message {:stop stop :error-message (failure :message) :failure failure}))

(defn- settle [message outcome error-body]
  (cond
    (outcome :cancelled) (failed message :aborted {:kind :cancelled :message "cancelled" :retryable false})
    (outcome :error) (failed message :error {:kind :transport :message (outcome :error) :retryable true})
    (>= (outcome :status) 300) (failed message :error (classify-error (outcome :status) (string error-body)))
    message))

(defn- collect-errors [error-body chunk]
  (when (< (length error-body) max-error-body)
    (buffer/push error-body (string/slice chunk 0 (min (length chunk) (- max-error-body (length error-body)))))))

# Streams one model turn. on-event sees each normalized event; returning :cancel stops the turn.
(defn provider-call [registry id request &named on-event transport cancel]
  (def stream (provider-stream registry id))
  (def error-body @"")
  (var cancel? false)
  (def on-chunk
     (fn [status chunk]
       (if (< status 300)
         (each event (stream-feed stream chunk)
           (when (and on-event (= :cancel (on-event event))) (set cancel? true)))
         (collect-errors error-body chunk))
       (when cancel? :cancel)))
  (def outcome (if cancel
                 ((or transport http-stream) (provider-request registry id request) on-chunk cancel)
                 ((or transport http-stream) (provider-request registry id request) on-chunk)))
  # The message records its source, which later requests compare against (replay-messages).
  (def message (merge (stream-finish stream)
                      {:provider id :api (get-in registry [:providers id :protocol]) :model (request :model)}))
  (def cost (usage-cost (or (provider-model registry id (request :model)) {}) message))
  (settle (if cost (merge message {:usage (merge (message :usage) {:cost cost})}) message)
          outcome error-body))

# Model discovery: {:models [...]} or {:failure classified-error}.
(defn provider-list-models [registry id &named transport]
  (def body @"")
  (def outcome ((or transport http-stream) (provider-models-request registry id)
                (fn [_ chunk] (buffer/push body chunk) nil)))
  (cond
    (outcome :error) {:failure {:kind :transport :message (outcome :error) :retryable true}}
    (>= (outcome :status) 300) {:failure (classify-error (outcome :status) (string body))}
    {:models (provider-models registry id (string body))}))
