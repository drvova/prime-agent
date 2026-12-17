# Isolated evaluation of untrusted Janet source (model output, candidate definitions).
# The native worker supplies the process boundary, the sandbox and the resource
# limits; this module only frames the request and the reply.

(def agent-modules (string/split "\n" (string/trim (slurp "agent/MODULES"))))
(def- max-output 65536)

(defn- shown [value]
  (if (bytes? value) (string value) (string/format "%.20q" value)))

# Runs inside the sandboxed worker: evaluates source in a fresh environment
# whose prototype holds the trusted modules, and prints one JSON reply.
(defn worker-main [source]
  (def output @"")
  (def env (table/setproto @{} (curenv)))
  (def reply
    (with-dyns [:out output :err output]
      (try {:ok true :value (shown (eval-string source env))}
        ([err] {:ok false :error (shown err)}))))
  (print (json-encode (merge reply {:output (string/slice output 0 (min max-output (length output)))}))))

(def- signals {6 "aborted (likely out of memory)" 9 "killed" 14 "wall-clock limit exceeded"
               24 "CPU limit exceeded"})

# {:ok true :value s :output s} or {:ok false :error s :output s?}.
# limits: {:cpu seconds :memory-mb n :wall seconds}, clamped natively.
(defn isolated-eval [source &named limits modules]
  (def run (native/isolate (or modules agent-modules) source (or limits {})))
  (def output (string/trimr (run :output)))
  (def reply (try (json-decode (last (string/split "\n" output))) ([_] nil)))
  (cond
    (run :exceeded) {:ok false :error "output limit exceeded"}
    (and (dictionary? reply) (= 0 (run :exit))) (table/to-struct reply)
    (pos? (run :signal)) {:ok false :error (get signals (run :signal) (string "signal " (run :signal)))}
    {:ok false :error (string "worker failed (exit " (run :exit) "): "
                              (string/slice output (max 0 (- (length output) 2000))))}))
