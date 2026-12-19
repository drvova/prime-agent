# Connects the shared protocol layer to a transport (http-stream by default):
# (transport http-request on-chunk) -> {:status n :error s? :cancelled bool?}.
# Every outcome is an assistant message; failures keep any partial content.

# One HTTP transfer driven from the calling fiber: the native side (transport.odin)
# enforces every policy and limit and never blocks, so other fibers run while this
# one waits; an idle transfer sleeps until its sockets have activity (native/http-wait).
# on-chunk sees (status bytes) per arrival; returning :cancel aborts, as does
# cancel ({:cancelled true}, one turn's cancel). Policy violations raise.
# An OAuth login's token is renewed natively first when it is due (oauth.odin); a login
# that expired and could not be renewed ends the request with the reason.
(defn- credential-fresh [name]
  (when (string? name) (try (native/credential-fresh name) ([_] nil))))

(defn http-stream [request on-chunk &opt cancel]
  (when-let [failure (credential-fresh (request :credential))]
    (break {:status 0 :error failure}))
  (def id (native/http-open request))
  (defer (native/http-close id)
    (var outcome nil)
    # The response headers Janet may read (transport.odin RESPONSE_HEADERS).
    (var headers nil)
    (while (nil? outcome)
      (def r (native/http-read id))
      (def data (r :data))
      (when (r :headers) (set headers (r :headers)))
      (if (or (and cancel (cancel :cancelled))
              (and (not (empty? data)) (= :cancel (on-chunk (r :status) data))))
        (set outcome {:status (r :status) :error "cancelled" :cancelled true :headers headers})
        (if (r :done)
          (set outcome {:status (r :status) :error (r :error) :cancelled (r :cancelled) :headers headers})
          (if (empty? data) (native/http-wait id) (ev/sleep 0)))))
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
# A 401 to an OAuth login renews it natively and retries once (OMP's auth-recovery refresh;
# nothing was streamed: events only arrive from a 2xx response).
(defn provider-call [registry id request &named on-event transport cancel]
  (var stream nil)
  (var error-body nil)
  (var cancel? false)
  (defn attempt []
    (set stream (provider-stream registry id))
    (set error-body @"")
    (def http (provider-request registry id request))
    # What the request's shaping tells the decoder (Claude Code's tool-name prefix).
    (merge-into (stream :state) (or (http :decode) {}))
    (def on-chunk
      (fn [status chunk]
        (if (< status 300)
          (each event (stream-feed stream chunk)
            (when (and on-event (= :cancel (on-event event))) (set cancel? true)))
          (collect-errors error-body chunk))
        (when cancel? :cancel)))
    [http (if cancel
            ((or transport http-stream) http on-chunk cancel)
            ((or transport http-stream) http on-chunk))])
  (def [http first-outcome] (attempt))
  (def outcome
    (if (and (= 401 (first-outcome :status)) (string? (http :credential))
             (nil? (try (native/credential-fresh (http :credential) true) ([err] err))))
      ((attempt) 1)
      first-outcome))
  (def message (stream-finish stream))
  (def cost (usage-cost (provider-model registry id (request :model)) (message :usage)))
  # The provider's request id (Anthropic's request-id header), OMP's requestId.
  (def request-id (get-in outcome [:headers "request-id"]))
  (def message (if cost (merge message {:usage (merge (message :usage) {:cost cost})}) message))
  (settle (if request-id (merge message {:request-id request-id}) message) outcome error-body))

# Model discovery: {:models [...]} or {:failure classified-error}.
(defn provider-list-models [registry id &named transport]
  (def body @"")
  (def outcome ((or transport http-stream) (provider-models-request registry id)
                (fn [_ chunk] (buffer/push body chunk) nil)))
  (cond
    (outcome :error) {:failure {:kind :transport :message (outcome :error) :retryable true}}
    (>= (outcome :status) 300) {:failure (classify-error (outcome :status) (string body))}
    {:models (provider-models registry id (string body))}))
