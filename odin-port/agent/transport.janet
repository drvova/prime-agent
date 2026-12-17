# Connects the shared protocol layer to a transport (native/http by default):
# (transport http-request on-chunk) -> {:status n :error s? :cancelled bool?}.
# Every outcome is an assistant message; failures keep any partial content.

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
(defn provider-call [registry id request &named on-event transport]
  (def stream (provider-stream registry id))
  (def error-body @"")
  (var cancel false)
  (def outcome
    ((or transport native/http) (provider-request registry id request)
     (fn [status chunk]
       (if (< status 300)
         (each event (stream-feed stream chunk)
           (when (and on-event (= :cancel (on-event event))) (set cancel true)))
         (collect-errors error-body chunk))
       (when cancel :cancel))))
  (settle (stream-finish stream) outcome error-body))

# Model discovery: {:models [...]} or {:failure classified-error}.
(defn provider-list-models [registry id &named transport]
  (def body @"")
  (def outcome ((or transport native/http) (provider-models-request registry id)
                (fn [_ chunk] (buffer/push body chunk) nil)))
  (cond
    (outcome :error) {:failure {:kind :transport :message (outcome :error) :retryable true}}
    (>= (outcome :status) 300) {:failure (classify-error (outcome :status) (string body))}
    {:models (provider-models registry id (string body))}))
