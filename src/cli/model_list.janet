# `prime-agent model list [search]` (pa-cli `list_models.rs`): the models a
# provider can be reached for (a credential stored in auth.json or its key in
# the launch environment), optionally fuzzy-filtered, as the catalog table.

(import ../ai/models :as models)
(import ../auth :as auth)
(import ../types :as types)
(import ./agents :as agents)

(defn format-token-count
  "`1M`/`1.3M`, `128K`/`163.8K`, plain below 1K."
  [n]
  (defn scaled [x unit] (if (= x (math/floor x)) (string/format "%d%s" x unit) (string/format "%.1f%s" x unit)))
  (cond (>= n 1e6) (scaled (/ n 1e6) "M")
        (>= n 1000) (scaled (/ n 1000) "K")
        (string n)))

(defn fuzzy-match?
  "Whether every word of `pattern` appears in `text` as a subsequence, case ignored."
  [pattern text]
  (def t (string/ascii-lower text))
  (all (fn [word]
         (var at 0)
         (each ch word
           (when at (set at (when-let [i (string/find (string/from-bytes ch) t at)] (inc i)))))
         (truthy? at))
       (filter |(not (empty? $)) (string/split " " (string/ascii-lower pattern)))))

(defn run
  "Run `model list [search]` for agent dir `dir` with launch environment `env`. Returns the exit code."
  [args dir env]
  (def search (get args 0))
  (def stored (auth/load (auth/auth-path dir)))
  (def scope (types/make-scope :cwd "/" :env env))
  (def available (filter |(and (not= ($ :provider) :faux)
                               (or (stored (string ($ :provider))) (models/env-key scope ($ :provider))))
                         models/catalog))
  (def shown (if search (filter |(fuzzy-match? search (string ($ :provider) " " ($ :id))) available) available))
  (cond
    (empty? available) (print "No models available. Use \"prime-agent login\" or store a provider's API key to reach a model.")
    (empty? shown) (print "No models matching \"" search "\"")
    (print (agents/format-table ["provider" "model" "context" "max-out" "thinking" "images"]
                                (map |[(string ($ :provider)) ($ :id) (format-token-count ($ :context))
                                       (format-token-count ($ :max-output)) (if ($ :reasoning) "yes" "no")
                                       (if (index-of "image" (get $ :input [])) "yes" "no")]
                                     (sort-by |(string ($ :provider) "\0" ($ :id)) (array/slice shown))))))
  0)
