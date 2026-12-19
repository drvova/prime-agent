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

# OMP's models.yml under home (HOME of a spawned omp) declaring each provider of paths
# ({id path}) at origin+path, keyed by OMP_TEST_KEY (bound natively to that baseUrl).
# models: {id yaml-lines} for a provider's models (default none).
(defn write-models-yml [home origin paths &opt models]
  (each d [home (string home "/.omp") (string home "/.omp/agent")] (os/mkdir d))
  (spit (string home "/.omp/agent/models.yml")
        (string "providers:\n"
                ;(seq [[id path] :in (sort (pairs paths))]
                   (string "  " id ":\n    baseUrl: " origin path "\n    apiKey: OMP_TEST_KEY\n    api: openai-completions\n"
                           "    models:" (get (or models {}) id " []") "\n")))))
