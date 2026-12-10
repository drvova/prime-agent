# A client over an in-process runtime, with the shape src/runtime/daemon.janet
# `connect` returns (@{:call :events :close :welcome}): the TUI drives a
# `--no-session` run on it, whose store is the run's own scratch directory
# and no daemon's. Results and events pass through JSON as they would on
# the wire, so the TUI reads the daemon's shapes.

(import ../std/json :as json)
(import ./rpc :as rpc)
(import ./bus :as bus)

(defn- wire [x] (json/decode (json/encode x)))

(defn connect
  "A client of runtime `rt`, served in this process."
  [rt]
  (def events (ev/chan 4096))
  (def conn (rpc/make-conn (fn [msg] (when (and (msg :event) (not (ev/full events))) (ev/give events (wire msg))))
                           "client"))
  @{:events events
    :welcome {:daemon "prime-agent" :protocol 2 :lastSeq (bus/last-seq (rt :bus))}
    :call (fn [method &opt params]
            (def r (rpc/dispatch rt conn {:id 0 :method method :params (wire (or params {}))}))
            (if (r :error) (error (r :error)) (wire (r :result))))
    :close (fn []
             (rpc/close-conn rt conn)
             (ev/give events nil))})
