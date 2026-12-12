# Refinement passes (ported from pa-core refinement): another model reads
# the conversation and proposes small Create/Update/Delete edits to the
# continual harness (src/continual.janet), which are validated and applied,
# and the pass is recorded as a harness entry of kind "refinement".
#
# A pass has a scope, as Rust's `HarnessScope`: by default it edits the
# session's own store (its local entries, harness-local/<id>/harness/), and
# with :global true the cross-session one (harness/). A local pass plans
# over both stores (the global entries are read-only context there) and a
# global one over the cross-session entries only; a session kept nowhere
# has no store of its own, so its local pass is refused. A rollback edits
# the store the pass it reverts edited.
#
# A pass is planned (a rollback of an earlier pass, or one capped model
# request), then applied against its store as it is after the request: an
# edit whose entry changed while the model planned is refused, never
# overwritten.
#
# The record (<store>refinement/<id>) is {:kind "refinement" :name id :text
# notice :result result}: :text is the notice the digest and the session read,
# :result the pass in the Rust result's shape ({:id :summary :rationale
# :expectedOutcome :appliedEdits [...] :rollbackOf :scope}), which a rollback reverts.
#
# The model call is a seam: `ask` is (fn [system user max-tokens] {:text
# :stop}), :stop :length meaning the reply was cut off at its output limit.

(use ./dsl)
(import ./log :as log)
(import ./schedule :as schedule)
(import ./std/json :as json)

(def kinds "The kinds a refinement edits." ["prompt" "memory" "skill" "subagent"])
(def actions "What an edit does." ["create" "update" "delete"])
(def max-output-tokens "The refiner's output cap." 32000)
(def review-max-output-tokens "The auto-refine review's output cap." 4096)
(def- context-overhead-tokens 1024)
(def- overview-limit 40)
(def- snippet-chars 240)
(def- history-limit 20)
(def- conversation-chars 80000)
(def- review-conversation-chars 40000)
(def- notice-content-chars 140)

(def truncated-json-error
  "The error of a reply cut off mid-JSON."
  "the model stopped before completing its JSON object. This usually means the output budget was exhausted; retry with a smaller request.")

(def system-prompt
  "The refiner's system prompt."
  ```You are Prime Agent's /refine continual harness subsystem.

Your job is to improve the editable continual harness state from the current trajectory.
This is similar in spirit to context compaction, but instead of summarizing the
conversation you emit precise Create, Update, or Delete edits to reusable state.
The continual harness is the persistent, editable set of prompt notes, memories,
skills, and subagent specs that lets Prime Agent improve reusable behavior
outside the token history.

Continual harness components:
- prompt: supplemental prompt notes only. The base system prompt is immutable and MUST NOT be rewritten.
- memory: durable facts, decisions, failures, preferences, and outcomes.
- skill: Janet source the kernel loads into every new session; define functions the model can call from an `eval` cell.
- subagent: reusable delegation specs, including purpose, instructions, and when to invoke. Include the call form: compose a concise task prompt and spawn with `(rlm-spawn "sub-task" :name "worker")`, which returns the child's answer (with `:background true`, its id at once: follow it with `agent-wait`). Children reply with `(agent-send message :to "parent")`. Do not invent wrappers like `run-subagent`.

Scope and persistence policy:
- The default editable continual harness store is local to the current Prime Agent session. Use it for session-specific progress, active task state, current-run coordination notes, temporary blockers, and project facts that should not affect other sessions.
- A caller may explicitly request global refinement. Global edits must be stable cross-session lessons, durable user preferences, reusable skills/subagents, or tool/environment facts that should affect future sessions.
- Entry ids in the harness overview carry a display-only `local:` or `global:` prefix. Always use the bare id (no prefix) in edits.
- All edits in one refinement apply only to the requested scope's store. During a local refinement, global entries are read-only context: never propose update or delete edits for them; create a local entry instead when a session-specific override is genuinely needed.
- Project/workspace-specific lessons may be persisted globally only when the title, path, or content explicitly names the project/workspace and the lesson is likely to be reused in future sessions for that project. Prefer local edits when the lesson only belongs in the current conversation.
- Use memory for declarative facts and preferences, skill for repeatable procedures, prompt for narrow behavioral policy addendums, and subagent for reusable delegation roles. Create or update the smallest relevant component.

Use the trajectory, current continual harness state, and prior refinement history. Prefer
small evidence-backed edits. If prior refinements caused issues, rollback or
replace the faulty editable entries. Never edit source files directly. Output
JSON only with this exact shape:

{
  "summary": "one sentence",
  "rationale": "why these edits are justified by trajectory evidence",
  "expectedOutcome": "what should improve and how to validate it",
  "edits": [
    {
      "action": "create|update|delete",
      "kind": "prompt|memory|skill|subagent",
      "id": "stable id for update/delete, optional for create",
      "title": "required for create/update except delete",
      "content": "required for create/update except delete",
      "path": "optional grouping path",
      "reason": "why this edit is useful"
    }
  ]
}```)

(def review-system-prompt
  "The automatic review gate's system prompt."
  ```You are Prime Agent's automatic /refine review gate.

Decide whether this checkpoint should run /refine. Auto /refine writes local continual harness state by default, so approve when the trajectory contains evidence useful to this session's future turns.
Reject one-off noise, unsupported hypotheses, and transient tool outputs. Ask for global refinement only for durable cross-session lessons or explicitly project-qualified lessons likely to be reused in future sessions.

Return JSON only:
{
  "shouldRefine": true|false,
  "rationale": "short reason",
  "instructions": "optional concise instructions for /refine if shouldRefine is true"
}```)

(defn- now-ms [] (math/floor (* 1000 (os/clock :realtime))))

(defn new-id
  "A refinement id: refine_<the ISO time's first 17 digits>."
  []
  (string "refine_" (string/slice (string/join (peg/match ~(any (+ (<- (range "09")) 1)) (schedule/iso (now-ms)))) 0 17)))

# ------------------------------------------------------------------
# Proposals

(defn incomplete-json?
  "Whether JSON text ends mid-value (an open string, object or array): a truncated reply."
  [text]
  (var depth 0)
  (var in-string false)
  (var escaped false)
  (each c text
    (cond
      escaped (set escaped false)
      in-string (cond (= c (chr "\\")) (set escaped true) (= c (chr `"`)) (set in-string false))
      (= c (chr `"`)) (set in-string true)
      (index-of c [(chr "{") (chr "[")]) (++ depth)
      (index-of c [(chr "}") (chr "]")]) (-- depth)))
  (or in-string (pos? depth)))

(defn- parse-candidate [text]
  (def [ok v] (protect (json/decode text)))
  (cond
    ok v
    (incomplete-json? text) (error truncated-json-error)
    (errorf "the model did not return valid JSON: %s" v)))

(defn extract-json-object
  "The JSON value of a reply: the whole text, a fenced block, or the braces sliced out of prose."
  [text]
  (def t (string/trim text))
  (def fence (string/find "```" t))
  (def open (string/find "{" t))
  (def close (last (string/find-all "}" t)))
  (cond
    (and (string/has-prefix? "{" t) (string/has-suffix? "}" t)) (parse-candidate t)
    (and fence (let [after (string/triml (string/triml (string/slice t (+ fence 3)) "json"))]
                 (string/find "```" after)))
    (let [after (string/triml (let [a (string/slice t (+ fence 3))]
                                (if (string/has-prefix? "json" a) (string/slice a 4) a)))]
      (parse-candidate (string/trim (string/slice after 0 (string/find "```" after)))))
    (and open close (> close open))
    (let [[ok v] (protect (json/decode (string/slice t open (inc close))))]
      (if ok v (parse-candidate (string/slice t open))))
    (incomplete-json? t) (error truncated-json-error)
    (error "Refiner did not return a JSON object")))

(defn parse-proposal
  ```A model reply as a proposal {:summary :rationale :expectedOutcome :edits};
  the edits keep invalid fields for the apply step to refuse.```
  [text]
  (def v (extract-json-object text))
  (unless (dictionary? v) (error "Refiner JSON must be an object"))
  (defn text-of [k fallback] (let [x (v k)] (if (string? x) x fallback)))
  {:summary (text-of :summary "Refined continual harness state")
   :rationale (text-of :rationale "")
   :expectedOutcome (text-of :expectedOutcome "")
   :edits (filter dictionary? (let [e (v :edits)] (if (indexed? e) e [])))})

(defn slug
  "An id from a title: lowercase letters and digits joined by underscores, at most 80 characters."
  [raw fallback]
  (def out @"")
  (each c (string/ascii-lower (string/trim raw))
    (if (or (<= 97 c 122) (<= 48 c 57))
      (buffer/push-byte out c)
      (unless (string/has-suffix? "_" out) (buffer/push out "_"))))
  (def s (string/slice (string/trim (string out) "_") 0 (min 80 (length (string/trim (string out) "_")))))
  (if (empty? s) fallback s))

(defn validate-edit
  "Why `edit` cannot be applied, or nil."
  [edit id]
  (def action (edit :action))
  (def kind (edit :kind))
  (cond
    (not (index-of action actions)) "unsupported action"
    (not (index-of kind kinds)) "unsupported kind"
    (and (= kind "prompt") (= id "base_system_prompt")) "base system prompt is not editable"
    (and (not= action "create") (not (string? (edit :id)))) (string action " requires id")
    (and (not= action "delete") (not (and (string? (edit :title)) (string? (edit :content)))))
    (string action " requires title and content")
    nil))

(def local-required
  "The refusal of a local pass in a session kept nowhere."
  "Local harness refinement requires a session directory; use global refinement instead.")

(defn store-base
  ```The key prefix of a pass's store: "global" the cross-session one, else
  the session's own, whose entries `local` (continual/local-prefix) addresses.```
  [scope local]
  (if (= scope "global")
    "harness/"
    (string (or local (error local-required)) "harness/")))

(defn- scope-of [base] (if (= base "harness/") "global" "local"))

(defn snapshot
  "The entries of the kinds a refinement edits in the store at `base`, by key."
  [store base]
  (def out @{})
  (each kind kinds
    (each k (log/keys-with-prefix store (string base kind "/"))
      (put out k (log/get-key store k))))
  out)

(defn apply-proposal
  ```Apply `proposal` to the store at `base` (store-base): each valid edit
  writes or removes its entry there. `baseline` (a `snapshot` taken before
  planning) refuses an edit whose entry changed since. `note` (fn [event
  keys]), when given, hears the cross-session entries the pass created
  (:created) and deleted (:forget) for the reuse ledger. Records the pass as
  <base>refinement/<id> and returns the result.```
  [store base proposal id &named baseline rollback-of note]
  (def scope (scope-of base))
  # A session's own entries are not the reuse ledger's.
  (def note (if (and note (= scope "global")) note (fn [_ _])))
  (def at (schedule/iso (now-ms)))
  (def modified @{})
  (def rows
    (map (fn [edit]
           (def computed (or (edit :id)
                             (when (= (edit :action) "create")
                               (slug (or (edit :title) (or (edit :kind) "memory")) (or (edit :kind) "memory")))))
           (def id* (string (or computed "")))
           (def row @{:action (if (index-of (edit :action) actions) (edit :action) "create")
                      :kind (if (index-of (edit :kind) kinds) (edit :kind) "memory")
                      :id id* :title (edit :title) :content (edit :content) :path (edit :path)
                      :reason (edit :reason) :applied false})
           (if-let [problem (validate-edit edit computed)]
             (put row :error problem)
             (let [k (string base (edit :kind) "/" id*)
                   before (log/get-key store k)]
               (put row :before before)
               (cond
                 (and baseline (not (modified k)) (not (deep= before (baseline k))))
                 (put row :error "entry changed during refinement planning")
                 (= (edit :action) "delete")
                 (if before
                   (do (log/delete-key store k) (put modified k true) (put row :applied true)
                     (note :forget [k]))
                   (put row :error "entry not found"))
                 (and (= (edit :action) "create") before) (put row :error "entry already exists")
                 (and (= (edit :action) "update") (nil? before)) (put row :error "entry not found")
                 (let [after {:kind (edit :kind) :name id* :title (edit :title) :text (edit :content)
                              :path (or (edit :path) (get before :path) "general") :source "refine"
                              :scope (when (= scope "local") "local")
                              :created_at (get before :created_at at) :updated_at at
                              :version (inc (get before :version 0)) :at (os/time)}]
                   (log/put-key store k after)
                   (when (nil? before) (note :created [k]))
                   (put modified k true)
                   (merge-into row {:after after :applied true})))))
           (table/to-struct row))
         (proposal :edits)))
  (def result {:id id :summary (proposal :summary) :rationale (proposal :rationale)
               :expectedOutcome (proposal :expectedOutcome) :appliedEdits rows :rollbackOf rollback-of
               :scope scope :created_at at})
  (def changes (map |(string ($ :action) " " ($ :kind) ":" ($ :id)) (filter |($ :applied) rows)))
  (def first-line (string (proposal :summary) (if (empty? changes) "" (string " (" (string/join changes ", ") ")"))))
  (log/put-key store (string base "refinement/" id)
               {:kind "refinement" :name id :at (os/time) :result result
                :scope (when (= scope "local") "local")
                :text (string first-line "\nEvidence: " (proposal :rationale)
                              "\nExpected outcome: " (proposal :expectedOutcome))})
  result)

(defn history
  ```The recorded passes' results, oldest first (ids sort by time): the
  cross-session store's, then, with `local`, the session's own; each with
  the :scope of the store it edited (pa-core merge_refinement_history).```
  [store &opt local]
  (sort-by |($ :id)
           (seq [base :in (if local ["harness/" (string local "harness/")] ["harness/"])
                 k :in (log/keys-with-prefix store (string base "refinement/"))
                 :let [r (get (log/get-key store k) :result)]
                 :when r]
             (merge {:scope (scope-of base)} r))))

(defn rollback-proposal
  "The proposal that reverts the applied edits of `target` (a recorded result)."
  [target]
  (def reason (string "Rollback " (target :id)))
  {:summary (string "Rollback refinement " (target :id))
   :rationale (string "Restores continual harness state snapshots from refinement " (target :id) ".")
   :expectedOutcome "Faulty refinement edits are reverted."
   :edits (seq [e :in (reverse (target :appliedEdits))
                :when (and (e :applied) (or (e :before) (e :after)))]
            (if-let [b (e :before)]
              {:action (if (e :after) "update" "create") :kind (e :kind) :id (e :id)
               :title (or (b :title) (b :name)) :content (b :text) :path (b :path) :reason reason}
              {:action "delete" :kind (e :kind) :id (e :id) :reason reason}))})

(defn- compact-text [text n]
  (def t (string/join (filter |(not (empty? $)) (string/split " " (string/replace-all "\n" " " (string/replace-all "\t" " " (or text ""))))) " "))
  (if (<= (length t) n) t (string (string/slice t 0 (- n 3)) "...")))

(defn notice-body
  "The notice of a result: its summary, then one line per applied edit, its id shown with its store's scope."
  [result]
  (string/join
    [(compact-text (result :summary) notice-content-chars)
     ;(seq [e :in (result :appliedEdits) :when (e :applied)
            :let [entry (or (e :after) (e :before))]]
        (string "- " (e :action) " " (e :kind) " [" (or (get entry :scope) (result :scope) "local") ":" (e :id) "] "
                (or (get entry :title) (e :id)) ": "
                (compact-text (get entry :text "") notice-content-chars)))]
    "\n"))

# ------------------------------------------------------------------
# Planning

(defn overview
  ```The harness state section of the refiner's prompt: per kind, its count
  and first entries, the cross-session ones, then (with `local`) the
  session's own, each id shown with its scope.```
  [store &opt local]
  (def lines @[])
  (each kind kinds
    (def ks (array/concat (map |[$ "global"] (log/keys-with-prefix store (string "harness/" kind "/")))
                          (if local (map |[$ "local"] (log/keys-with-prefix store (string local "harness/" kind "/"))) [])))
    (array/push lines (string kind ": " (length ks)))
    (each [k scope] (take overview-limit ks)
      (def e (log/get-key store k))
      (array/push lines (string "- [" scope ":" (e :name) "] " (or (e :title) (e :name)) " (" (get e :path "general")
                                ", v" (get e :version 1) "): "
                                (let [c (compact-text (e :text) (inc (length (or (e :text) ""))))]
                                  (string/slice c 0 (min snippet-chars (length c)))))))
    (when (> (length ks) overview-limit)
      (array/push lines (string "- +" (- (length ks) overview-limit) " more " kind " entries"))))
  (string/join lines "\n"))

(defn history-text
  "The refinement history section of the refiner's prompt: the last 20 passes."
  [results]
  (if (empty? results)
    "No prior refinement history."
    (string/join
      (map (fn [r]
             (string "[" (r :id) "]" (if (r :rollbackOf) (string " rollbackOf=" (r :rollbackOf)) "") " " (r :summary) "\n"
                     (string/join (map |(string (if ($ :applied) "applied" "failed") " " ($ :action) " " ($ :kind) ":" ($ :id))
                                       (r :appliedEdits)) ", ")
                     "\nExpected outcome: " (r :expectedOutcome)))
           (array/slice results (max 0 (- (length results) history-limit))))
      "\n\n")))

(defn conversation-text
  "The conversation the refiner reviews, its last `cap` characters."
  [messages cap]
  (def text (string/join (map (fn [m] (string "[" (m :role) "]: " (get m :text ""))) messages) "\n\n"))
  (if (<= (length text) cap) text (string/slice text (- (length text) cap))))

(defn fit-request
  ```Fit a request to `model` ({:context :max-output}): the prompt `build`
  makes of the conversation is cut from its front (by bisection) until it
  fits with `system` and room for output. Returns [max-tokens prompt].```
  [model system conversation build reserve]
  (def window (model :context))
  (def system-reserve (+ (length system) context-overhead-tokens))
  (def budget (- window (min (model :max-output) reserve (div window 2))))
  (var prompt (build conversation))
  (when (and (> (+ system-reserve (length prompt)) budget) (not (empty? conversation)))
    (defn of-length [n]
      (build (string "[Earlier conversation omitted to fit the model context.]\n"
                     (string/slice conversation (- (length conversation) n)))))
    (var low 0)
    (var high (length conversation))
    (while (< low high)
      (def mid (math/ceil (/ (+ low high) 2)))
      (if (<= (+ system-reserve (length (of-length mid))) budget) (set low mid) (set high (dec mid))))
    (set prompt (of-length low)))
  (def max-tokens (min (model :max-output) (- window (+ system-reserve (length prompt)))))
  (when (<= max-tokens 0)
    (error "Refinement prompt leaves no room for output in the model's context window; retry with a smaller request."))
  [max-tokens prompt])

(def in-history
  "The `<conversation>` section of a request forked from the session's own history."
  "The conversation to review is this request's history, above this message.")

(def global-scope-policy
  "A global pass's scope section."
  "Requested refinement scope: global. Only propose stable cross-session continual harness edits, durable user preferences, reusable skills/subagents, or explicitly project-qualified facts that should affect future Prime Agent sessions. Do not persist session-only progress, temporary blockers, or current-run coordination globally.")

(def local-scope-policy
  "A local pass's scope section."
  "Requested refinement scope: local. Prefer local continual harness edits for current task progress, temporary blockers, current-run coordination, and project facts that are not clearly reusable across Prime Agent sessions. Global entries in the overview are read-only context: do not propose update or delete edits for them; create a local entry instead if an override is needed.")

(defn- reply-text [reply max-tokens failure]
  (when (= (reply :stop) :length)
    (errorf "%s: the model hit its output limit (%d tokens)" failure max-tokens))
  (get reply :text ""))

(defn- bare-ids
  "`proposal` with the display-only local:/global: prefixes dropped from its edits' ids."
  [proposal]
  (merge proposal
         {:edits (map (fn [e]
                        (def id (e :id))
                        (if-let [[bare] (and (string? id) (peg/match ~(* (+ "local:" "global:") (<- (any 1)) -1) id))]
                          (merge e {:id bare})
                          e))
                      (proposal :edits))}))

(defn plan
  ```Plan a pass without changing the store: a rollback of `:rollback` (a
  recorded pass's id), or the refiner's proposal over `messages`, focused by
  `:instructions`. It edits the session's own store, whose entries `:local`
  (continual/local-prefix) addresses, unless `:global` (a rollback: the
  store its pass edited). `model` is the session's {:context :max-output}.
  Under `:forked` the request is forked from the session's own history
  (`ask` sends it there), so the prompt points at it instead of carrying the
  conversation. Returns {:proposal :id :rollback-of :base :baseline}: the
  store's key prefix and its entries as they were before the request.```
  [store messages model ask &named instructions rollback forked global local]
  (def id (new-id))
  (def past (history store local))
  (if rollback
    (let [target (or (find |(= ($ :id) rollback) past) (errorf "Refinement %s not found" rollback))
          base (store-base (target :scope) local)]
      {:proposal (bare-ids (rollback-proposal target)) :id id :rollback-of rollback
       :base base :baseline (snapshot store base)})
    (let [base (store-base (if global "global" "local") local)
          baseline (snapshot store base)
          state (overview store (unless global local))
          hist (history-text past)
          build (fn [conversation]
                  (string/join
                    [(string "<current_harness_state>\n" state "\n</current_harness_state>")
                     (string "<refinement_history>\n" hist "\n</refinement_history>")
                     (string "<conversation>\n" (if forked in-history conversation) "\n</conversation>")
                     (string "<scope_policy>\n" (if global global-scope-policy local-scope-policy) "\n</scope_policy>")
                     ;(if instructions [(string "<user_refine_instructions>\n" instructions "\n</user_refine_instructions>")] [])
                     "Return only JSON edits. If no useful edit is justified, return an empty edits array with a rationale."]
                    "\n\n"))
          [max-tokens prompt] (fit-request model system-prompt
                                           (if forked "" (conversation-text messages conversation-chars))
                                           build max-output-tokens)
          reply (ask system-prompt prompt (min max-tokens max-output-tokens))]
      {:proposal (bare-ids (parse-proposal (reply-text reply max-tokens "Refinement failed"))) :id id
       :base base :baseline baseline})))

(defn run
  ```One pass: plan it, then apply it to its store as it is now (refusing
  edits to entries that changed meanwhile; `note` as `apply-proposal`'s).
  Options as `plan`'s. Returns the recorded result.```
  [store messages model ask &named instructions rollback note forked global local]
  (def p (plan store messages model ask :instructions instructions :rollback rollback :forked forked
               :global global :local local))
  (apply-proposal store (p :base) (p :proposal) (p :id) :baseline (p :baseline) :rollback-of (p :rollback-of) :note note))

(defn review
  ```The automatic review gate: whether this checkpoint (`reason`, after
  `turns` model turns since the last review) should run a pass (`:forked`
  as `plan`'s; `:local` the session's own entries, shown beside the
  cross-session ones). Returns {:should-refine :rationale :instructions}.```
  [store messages model ask reason turns &named forked local]
  (def state (overview store local))
  (def hist (history-text (history store local)))
  (def [max-tokens prompt]
    (fit-request model review-system-prompt (if forked "" (conversation-text messages review-conversation-chars))
                 (fn [conversation]
                   (string/join
                     [(string "<trigger>\n" reason "; " turns " assistant turns since last auto-refine review\n</trigger>")
                      (string "<current_harness_state>\n" state "\n</current_harness_state>")
                      (string "<refinement_history>\n" hist "\n</refinement_history>")
                      (string "<conversation>\n" (if forked in-history conversation) "\n</conversation>")
                      "Return shouldRefine=true when the trajectory contains evidence useful to this session's future turns. Prefer local harness edits for current task progress, temporary blockers, and current-run coordination. Ask for global refinement only for durable cross-session lessons or explicitly project-qualified lessons likely to be reused in future sessions."]
                     "\n\n"))
                 review-max-output-tokens))
  (def v (extract-json-object (reply-text (ask review-system-prompt prompt (min max-tokens review-max-output-tokens))
                                          max-tokens "Auto-refine review failed")))
  {:should-refine (= true (get v :shouldRefine))
   :rationale (let [r (get v :rationale)] (if (string? r) r "No rationale provided."))
   :instructions (let [i (get v :instructions)] (when (string? i) i))})

# ------------------------------------------------------------------
# The kernel function

(def-tool refine
  ```Schedule a refinement for when the turn ends: another model reads the
  conversation and applies small, evidence-backed edits to the harness,
  recorded as a "refinement" entry; :instructions focus it on one
  observation. It edits this session's own store unless :global true
  targets the cross-session one (a session kept nowhere has only that).
  Returns {:scheduled true} or {:scheduled false :reason r};
  calling again before the turn ends only updates the instructions.
  :rollback names an earlier pass to revert instead, in the store it edited. With :plan-only nothing
  is scheduled: a suggested diagnose, update, validate plan for the
  observation :instructions. With :status nothing is scheduled
  either: {:pending bool}.```
  {:effect :state}
  [&named instructions [:maybe :string] status [:maybe :boolean] plan-only [:maybe :boolean]
   rollback [:maybe :string] global [:maybe :boolean]]
  (cond
    (and status (or instructions plan-only rollback global))
    (error "refine: :status takes no instructions, :plan-only, :rollback or :global")
    status ((ctx :host-call) "refine.status" {})
    plan-only (if (string? instructions)
                [(string "Diagnose the repeated failure or opportunity: " instructions)
                 "Update the smallest useful prompt note, memory item, skill, or subagent spec."
                 "Run the next action with the changed harness state, then record the outcome."]
                (error "refine: :plan-only needs the observation as its instructions"))
    ((ctx :host-call) "refine.run" {:instructions instructions :rollback rollback :global global})))
