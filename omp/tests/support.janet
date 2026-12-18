# Shared test helpers.
(defn fails? [f] (try (do (f) false) ([err] true)))
(defn read-fixture [name] (string (slurp (string "tests/fixtures/" name))))
(defn feed-all [stream text &opt step]
  (def events @[])
  (def n (or step (length text)))
  (loop [i :range [0 (length text) n]]
    (array/concat events (stream-feed stream (string/slice text i (min (length text) (+ i n))))))
  events)

# OMP's coding tools over evaluate (an eval session's), from the built-in tool table
# (agent/assembly.janet), by name.
(defn coding-tools [evaluate &named edit-mode attachment]
  (session-tools {:omp true :edit-mode (or edit-mode :replace) :evaluate evaluate :attachment attachment
                  :config {:allow-tools ["read" "write" "edit" "grep" "glob" "bash" "ast_grep" "ast_edit"]}}))
