# The continual harness: what a session learns and keeps, as data and code.
#
# Entries are kept in the agent store, a session's own under
# harness-local/<session id>/<kind>/<name> and the cross-session ones
# (`:global true`) under harness/<kind>/<name>:
#   skill       Janet source, loaded into every new session's kernel
#   memory      a note the system prompt lists in later sessions
#   prompt      an addition to the system prompt
#   subagent    a reusable brief for rlm-spawn (a delegation role)
#   refinement  a record of a refinement pass
# A cell reaches the store through the kernel's host calls (the daemon owns
# the file); skills are simply code evaluated in the session's sandbox. A
# session's own entries reach only that session (its prompt, digest and
# kernel when it opens again); a session kept nowhere has no store of its
# own. The reuse ledger counts the cross-session entries only. What a
# session sees is both stores merged (`merged`, pa-core
# merge_harness_states): each entry with its scope, "global" or "local".

(use ./dsl)
(import ./log :as log)
(import ./kernel/worker :as worker)
(import ./reuse :as reuse)
(import ./harness_ranking :as ranking)

(def kinds "Entry kinds." ["skill" "memory" "prompt" "subagent" "refinement"])

(defn- key-of [kind name] (string "harness/" kind "/" name))

(defn local-prefix
  "Where the entries of session `session-id` are kept."
  [session-id]
  (string "harness-local/" session-id "/"))

(defn handle
  ```Answer a kernel host call against `store`, or return :unhandled.
  Calls: harness.put {:kind :name :text}, harness.get, harness.delete,
  harness.query {:kind :view :query :limit}, each on the session's own
  entries (`local`, its local-prefix; nil for a session kept nowhere, whose
  writes are refused and reads find nothing) or,
  with :global true, the cross-session ones; a :query answers the entries
  ranked by it (src/harness_ranking.janet), :view "reuse" the reuse ledger's rows
  (src/reuse.janet) as `session-id` sees them. `note` (fn [event keys]), when given, hears what the
  call did to the entries for the reuse ledger: :created, :used or :forget.```
  [store call payload &opt note session-id local]
  (defn check-kind [k] (unless (index-of k kinds) (errorf "harness: unknown kind %v" k)) k)
  # A name written as the digest and the overview show it, global:<name> or
  # local:<name>, is read bare; its global: prefix selects the cross-session
  # store, and local: leaves the store :global names (harness.rs `store`).
  (def [shown name] (or (when (string? (payload :name))
                          (peg/match ~(* (<- (+ "global" "local")) ":" (<- (some 1)) -1) (payload :name)))
                        [nil (payload :name)]))
  (def payload (merge payload {:name name} (if (= shown "global") {:global true} {})))
  (def global (payload :global))
  # A session kept nowhere has no store of its own: a write there is refused,
  # a read finds it empty (harness.rs `writable` and `read`).
  (def unsaved (and (not global) (not local)))
  (when (and unsaved (index-of call ["harness.put" "harness.delete"]))
    (error "harness: an unsaved session has no store of its own: pass :global true"))
  (def ledger (or note (fn [_ _])))
  # A session's own entries are not counted by the reuse ledger.
  (def note (if global ledger (fn [_ _])))
  (def base (if global "harness/" (string local "harness/")))
  (defn key-of [kind name] (string base kind "/" name))
  (case call
    "harness.put" (let [key (key-of (check-kind (payload :kind)) (payload :name))]
                    (log/put-key store key
                                 {:kind (payload :kind) :name (payload :name) :text (payload :text)
                                  :at (os/time) :scope (unless global "local")})
                    (note :created [key])
                    true)
    "harness.get" (let [key (key-of (check-kind (payload :kind)) (payload :name))
                        e (unless unsaved (log/get-key store key))]
                    (when e (note :used [key]))
                    (get e :text))
    "harness.delete" (let [key (key-of (check-kind (payload :kind)) (payload :name))]
                       (log/delete-key store key)
                       (note :forget [key])
                       true)
    "harness.query" (let [prefix (if (payload :kind) (key-of (check-kind (payload :kind)) "") base)
                          keys (if unsaved @[] (log/keys-with-prefix store prefix))
                          found (map |(log/get-key store $) keys)]
                      (cond
                        (payload :query)
                        (let [limit (get payload :limit ranking/search-limit)]
                          (unless (and (int? limit) (pos? limit)) (error "harness: limit must be a positive integer"))
                          (when (payload :view) (error "harness: a query takes no view"))
                          (def ranked (ranking/search found (payload :query) limit))
                          (note :used (map |(key-of ($ :kind) ($ :name)) ranked))
                          ranked)
                        (payload :limit) (error "harness: :limit goes with a query")
                        (case (payload :view)
                          nil (do (note :used keys) found)
                          "reuse" (reuse/report store (map |(log/get-key store $) (log/keys-with-prefix store "harness/"))
                                                session-id)
                          (errorf "harness: unknown view %v" (payload :view)))))
    :unhandled))

(defn entries
  ```Every entry of `kind`, by name: the cross-session ones, then those of
  the session whose entries `local` (local-prefix) addresses, when given.```
  [store kind &opt local]
  (def ks (log/keys-with-prefix store (key-of kind "")))
  (when local (array/concat ks (log/keys-with-prefix store (string local (key-of kind "")))))
  (map |(log/get-key store $) ks))

(defn merged
  ```Every entry the session whose own entries `local` (local-prefix; nil
  for none) addresses sees, kind by kind: the cross-session ones, then its
  own, each with its :scope ("global" or "local").```
  [store &opt local]
  (def out @[])
  (each kind kinds
    (each k (log/keys-with-prefix store (key-of kind ""))
      (array/push out (merge (log/get-key store k) {:scope "global"})))
    (when local
      (each k (log/keys-with-prefix store (string local (key-of kind "")))
        (array/push out (merge (log/get-key store k) {:scope "local"})))))
  out)

(defn load-skills
  "Evaluate every stored skill in a kernel (with the session's own, `local`); returns [{:name :status :error}]."
  [store k &opt local]
  (map (fn [e]
         (def r (worker/kernel-eval k (e :text) :timeout 30))
         {:name (e :name) :status (r :status) :error (r :error)})
       (entries store "skill" local)))

(def-tool harness-put
  ```Keep an entry: kind "skill" (Janet source), "memory", "prompt",
  "subagent" (a reusable brief for rlm-spawn) or "refinement". It goes to
  this session's own store, which only this session reads, unless :global
  true selects the cross-session one; a name written global:<name> or
  local:<name>, as the digest shows it, selects its store too. A session
  kept nowhere has no store of its own.```
  {:effect :state}
  [kind [:enum "skill" "memory" "prompt" "subagent" "refinement"] name :string text :string
   &named global [:maybe :boolean]]
  ((ctx :host-call) "harness.put" {:kind kind :name name :text text :global global}))

(def-tool harness-get
  "An entry's text, or nil (:global true reads the cross-session store)."
  {:effect :read}
  [kind [:enum "skill" "memory" "prompt" "subagent" "refinement"] name :string &named global [:maybe :boolean]]
  ((ctx :host-call) "harness.get" {:kind kind :name name :global global}))

(def-tool harness-delete
  "Remove an entry (:global true from the cross-session store)."
  {:effect :state}
  [kind [:enum "skill" "memory" "prompt" "subagent" "refinement"] name :string &named global [:maybe :boolean]]
  ((ctx :host-call) "harness.delete" {:kind kind :name name :global global}))

(def-tool harness-query
  ```Entries (all, or of :kind) as [{:kind :name :text :at} ...]. With a
  `query`, the entries matching its words, best first, at most :limit
  (default 10): a word counts more in more of an entry's title, text and
  name, and a word few entries hold outweighs one most of them hold. With
  :view "reuse", each entry's reuse instead: its standing ("new", "unused",
  "used-once", "reused") and how many later sessions were offered and used it:
  the cross-session entries, the only ones it counts. Reads this session's
  own store unless :global true.```
  {:effect :read}
  [&opt query [:maybe :string]
   &named kind [:maybe [:enum "skill" "memory" "prompt" "subagent" "refinement"]] view [:maybe [:enum "reuse"]]
   limit [:maybe :integer] global [:maybe :boolean]]
  ((ctx :host-call) "harness.query" {:kind kind :view view :query query :limit limit :global global}))
