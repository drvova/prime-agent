# The continual harness: what a session learns and keeps, as data and code.
#
# Entries are kept in the agent store under harness/<kind>/<name>:
#   skill       Janet source, loaded into every new session's kernel
#   memory      a note the system prompt lists in later sessions
#   prompt      an addition to the system prompt
#   refinement  a record of a refinement pass
# A cell reaches the store through the kernel's host calls (the daemon owns
# the file); skills are simply code evaluated in the session's sandbox.

(use ./dsl)
(import ./log :as log)
(import ./kernel/worker :as worker)

(def kinds "Entry kinds." ["skill" "memory" "prompt" "refinement"])

(defn- key-of [kind name] (string "harness/" kind "/" name))

(defn handle
  ```Answer a kernel host call against `store`, or return :unhandled.
  Calls: harness.put {:kind :name :text}, harness.get, harness.delete,
  harness.query {:kind}.```
  [store call payload]
  (defn check-kind [k] (unless (index-of k kinds) (errorf "harness: unknown kind %v" k)) k)
  (case call
    "harness.put" (do (check-kind (payload :kind))
                    (log/put-key store (key-of (payload :kind) (payload :name))
                                 {:kind (payload :kind) :name (payload :name) :text (payload :text)
                                  :at (os/time)})
                    true)
    "harness.get" (get (log/get-key store (key-of (check-kind (payload :kind)) (payload :name))) :text)
    "harness.delete" (do (log/delete-key store (key-of (check-kind (payload :kind)) (payload :name))) true)
    "harness.query" (let [prefix (if (payload :kind) (key-of (check-kind (payload :kind)) "") "harness/")]
                      (map |(log/get-key store $) (log/keys-with-prefix store prefix)))
    :unhandled))

(defn entries
  "Every entry of `kind`, oldest first by name."
  [store kind]
  (map |(log/get-key store $) (log/keys-with-prefix store (key-of kind ""))))

(defn load-skills
  "Evaluate every stored skill in a kernel; returns [{:name :status :error}]."
  [store k]
  (map (fn [e]
         (def r (worker/kernel-eval k (e :text) :timeout 30))
         {:name (e :name) :status (r :status) :error (r :error)})
       (entries store "skill")))

(def-tool harness-put
  "Keep an entry: kind \"skill\" (Janet source), \"memory\", \"prompt\" or \"refinement\"."
  {:effect :state}
  [kind [:enum "skill" "memory" "prompt" "refinement"] name :string text :string]
  ((ctx :host-call) "harness.put" {:kind kind :name name :text text}))

(def-tool harness-get
  "An entry's text, or nil."
  {:effect :read}
  [kind [:enum "skill" "memory" "prompt" "refinement"] name :string]
  ((ctx :host-call) "harness.get" {:kind kind :name name}))

(def-tool harness-delete
  "Remove an entry."
  {:effect :state}
  [kind [:enum "skill" "memory" "prompt" "refinement"] name :string]
  ((ctx :host-call) "harness.delete" {:kind kind :name name}))

(def-tool harness-query
  "Entries (all, or of :kind) as [{:kind :name :text :at} ...]."
  {:effect :read}
  [&named kind [:maybe [:enum "skill" "memory" "prompt" "refinement"]]]
  ((ctx :host-call) "harness.query" {:kind kind}))
