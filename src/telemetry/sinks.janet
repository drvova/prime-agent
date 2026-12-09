# Where telemetry batches go (`pa-telemetry` `sinks`). A sink is
# {:name n :send (fn [install-id events] outcome)}: the outcome :sent, or
# anything else (an error, :dropped) for a batch the worker should retry.
# A sink may block or never return; the delivery worker bounds every call,
# so no caller ever waits on one.
#
# An event is {:id :name :timestamp-ms :properties}; on the wire it is
# {id, name, timestamp (ISO-8601 UTC), properties}.

(import ../std/http :as http)
(import ../std/json :as json)
(import ../transcript :as transcript)
(import ./platform :as platform)

(defn wire-event
  "An event in its wire shape."
  [e]
  {"id" (e :id) "name" (e :name) "timestamp" (transcript/iso-time (e :timestamp-ms))
   "properties" (e :properties)})

(defn batch-body
  "The analytics request body: {installation_id, events}."
  [install-id events]
  {"installation_id" install-id "events" (map wire-event events)})

(def request-timeout "Seconds the analytics request may take." 1.5)

(defn analytics-sink
  ```The product analytics destination: POST the batch as JSON to `endpoint`
  (no credentials), bounded by `timeout` seconds (default 1.5). A 2xx answer
  that accepted nothing (`{"accepted": 0}`) drops the batch for a retry.
  The request runs on a thread of its own: resolving the endpoint's name
  blocks, and no event loop that paints may wait on it.```
  [endpoint &named timeout env]
  (def url (http/parse-url endpoint))
  {:name "analytics"
   :send (fn [install-id events]
           (def body (json/encode (batch-body install-id events)))
           (def headers {"Content-Type" "application/json"
                         "User-Agent" (string "prime-agent/" platform/version)})
           (def opts {:headers headers :body body :timeout (or timeout request-timeout)
                      :proxy (http/proxy-for (or env {}) url)})
           (def done (ev/thread-chan 1))
           (ev/thread (fn [] (ev/give done (protect (let [res (http/request "POST" endpoint opts)]
                                                       [(res :status) (res :body)]))))
                      nil :n)
           (def [ok r] (ev/take done))
           (unless ok (error r))
           (def [status text] r)
           (def answer (try (json/decode text) ([_] nil)))
           (if (and (<= 200 status 299) (not (and (dictionary? answer) (= 0 (answer :accepted)))))
             :sent
             :dropped))})

(def mirror-file "The local mirror's file name in the agent dir." "telemetry.jsonl")
(def mirror-max-bytes "The size at which the local mirror rotates to telemetry.jsonl.1." (* 5 1024 1024))

(defn file-sink
  ```The local transparency mirror: every delivered event appended as one JSON
  line (its wire shape plus distinct_id) to `path`, mode 0600; past
  `max-bytes` (default 5 MiB) the file rotates to `<path>.1` first.```
  [path &named max-bytes]
  {:name "mirror"
   :path path
   :send (fn [install-id events]
           (when-let [st (os/stat path)]
             (when (>= (st :size) (or max-bytes mirror-max-bytes))
               (os/rename path (string path ".1"))))
           (def payload (buffer))
           (each e events
             (buffer/push payload (json/encode (merge (wire-event e) {"distinct_id" install-id})) "\n"))
           (def f (os/open path :wca 8r600))
           (defer (:close f) (:write f payload))
           (os/chmod path 8r600)
           :sent)})
