# The automatic refinement trigger (pa-core session_engine/auto_refine_trigger.rs
# and refine.rs's gates): after a settled turn, a review asks whether the
# trajectory holds evidence worth a refinement pass, and an approved review
# runs one (src/refinement.janet).
#
# What arms a review: a compaction since the last one (`compact`), or
# `turnInterval` settled turns since the last review (every settled turn
# under `everyTurn`, which also skips the cooldown). A review inside
# `cooldownMs` of the last one is not run; the counts wait for the next.
# The gates are the settings' `autoRefine` block with the Rust defaults
# (turn interval 25, at least 1; compaction on; a 20 minute cooldown), but
# the review runs only where `autoRefine.enabled` is true: unconfigured, a
# session makes no model request the user did not ask for.
#
# The round starts at the turn's end, after the reply settled, on a task of
# its own (engine/refine_flight), and its pass commits at the session's next
# idle boundary; its notice is the conversation's next row. Under
# `autoRefine.sharedPrefix` (on unless false) its two requests are forked
# from the session's own request (session_engine/refine_prefix.rs): the
# conversation is their history and the refiner's prompt one user message
# after it, where the session's model serves the round and the history fits.

(import ../refinement :as refinement)

(def compact-reason "The reason a compaction's review names." "compact")
(def turns-reason "The reason a turn count's review names." "turns")

(defn gates
  ```The resolved gates of a settings `autoRefine` block (nil when the block
  does not turn it on): {:turn-interval :compact :cooldown-ms :every-turn
  :shared-prefix}.```
  [block]
  (when (= true (get block :enabled))
    {:turn-interval (max 1 (get block :turnInterval 25))
     :compact (get block :compact true)
     :cooldown-ms (get block :cooldownMs (* 20 60 1000))
     :every-turn (get block :everyTurn false)
     :shared-prefix (not= false (get block :sharedPrefix))}))

(defn make-state "A session's trigger state." []
  @{:compaction-pending false :settled 0 :last-review-at nil})

(defn note-compaction "A compaction happened: the next settled turn may review." [state]
  (put state :compaction-pending true))

(def instructions-reserve-tokens
  "The input a shared-prefix round's appended instructions may take."
  16384)

(defn shared-prefix-instructions
  "The one user message a shared-prefix request appends to the session's history."
  [system prompt]
  (string "<refiner_instructions>\n" system "\n</refiner_instructions>\n\n" prompt))

(defn instructions
  "The instructions an approved review carries into its pass."
  [reason review]
  (string "Automatic refine review triggered by " reason
          ". Only create/update/delete local harness entries if there is clear evidence that should help this session continue. Prefer an empty edits array over speculative or one-off memories. Do not promote anything global unless explicitly requested. Reviewer rationale: "
          (review :rationale)
          (if-let [i (review :instructions)] (string "\n\nReviewer instructions: " i) "")))

(defn due
  ```Count one settled turn and say what arms a review now: :compaction,
  :turns, or nil (nothing, or inside the cooldown at `now` ms).```
  [state g now]
  (update state :settled inc)
  (def trigger (cond (and (g :compact) (state :compaction-pending)) :compaction
                     (or (g :every-turn) (>= (state :settled) (g :turn-interval))) :turns))
  (def cooling (and (not (g :every-turn)) (state :last-review-at)
                    (< (- now (state :last-review-at)) (g :cooldown-ms))))
  (when (and trigger (not cooling)) trigger))

(defn plan
  ```Review the trajectory for `trigger` and, when approved, plan a pass:
  `ask` and `model` as refinement/review's, `forked` when `ask` forks the
  session's own request, `local` the session's own entries (a pass edits
  them). Resets the counts. Returns nil (declined) or the plan
  (refinement/plan's), which engine/refine_flight commits.```
  [state store messages model ask trigger now &named forked local]
  (def reason (if (= trigger :compaction) compact-reason turns-reason))
  (def turns (state :settled))
  (put state :compaction-pending false)
  (put state :settled 0)
  (put state :last-review-at now)
  (def review (refinement/review store messages model ask reason turns :forked forked :local local))
  (when (review :should-refine)
    (refinement/plan store messages model ask :instructions (instructions reason review) :forked forked :local local)))
