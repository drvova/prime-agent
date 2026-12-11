# The kernel's adoption facts, counted per session (`pa-core`
# `session_engine/telemetry/capability_counts`, `readonly_cache`,
# `test_summaries`).
#
# A kernel reports what its features did (a command answered from the
# cache, a test run summarized, an output condensed) as facts: counts only,
# never a command, a path or output. A session folds each into its
# capability counts, and when it ends each capability event of the catalog
# whose counts are not all zero is emitted once, with every counted
# property of its rule (a derived one after them).

(import ../telemetry/catalog :as catalog)

(defn- spill-bytes-bucket [bytes]
  (def mb (* 1024 1024))
  (cond (zero? bytes) "none" (< bytes mb) "lt_1mb" (< bytes (* 16 mb)) "lt_16mb"
        (< bytes (* 64 mb)) "lt_64mb" (< bytes (* 256 mb)) "lt_256mb" "ge_256mb"))

(def- derived
  "Properties derived from a count rather than counted: property -> [source derive]."
  {"spill_bytes_bucket" ["spill_bytes" spill-bytes-bucket]})

(def- fact-properties
  "Each fact's counted properties, by the name the kernel reports it under."
  {"command_cache.fact"
   (fn [p] [[(string "readonly_cache_" (if (= (p :source) "fs.read") "fs_read_" "")
                     (if (p :hit) "hit" "miss") "_count") 1]])
   "tests.summary"
   (fn [p] [["test_summary_count" 1]
            ["test_summary_failing_count" (if (pos? (p :failed)) 1 0)]
            ["test_summary_failed_test_count" (p :failed)]
            ["test_summary_failure_handle_count" (p :failures)]
            ["test_summary_stored_count" (if (p :stored) 1 0)]])
   "output.condensed" (fn [_] [["condensed_output_count" 1]])
   # The session engine's own: `better`'s (engine/better) and a brief scaled
   # to the delegation bound.
   "better.fact"
   (fn [p]
     (unless (index-of (p :fact) ["run" "completed" "cancelled" "failed" "sent_as_is" "edited" "discarded"
                                  "brief_run" "brief_unchanged" "verification_pass" "check_round"
                                  "check_passed" "check_failed"])
       (errorf "better fact %v is not counted" (p :fact)))
     [[(string "better_" (p :fact) "_count") 1]])
   "rlm.depth_scaled_brief" (fn [_] [["rlm_depth_scaled_brief_count" 1]])})

(defn note
  "Fold kernel fact `name` (with `props`) into a session's `counts`; a fact with no properties is an error naming it."
  [counts name props]
  (def f (or (fact-properties name) (errorf "kernel fact %s has no telemetry properties" name)))
  (each [k n] (f props) (put counts k (+ (get counts k 0) n))))

(defn- event-properties
  "Rule `r`'s properties from `counts`, or nil when every count is zero."
  [r counts session-id]
  (var active false)
  (def counted @{"session_id" session-id})
  (def later @{})
  (each [k _] (r :properties)
    (unless (= k "session_id")
      (if-let [[source derive] (derived k)]
        (do (when (pos? (get counts source 0)) (set active true))
          (put later k (derive (get counts source 0))))
        (do (when (pos? (get counts k 0)) (set active true))
          (put counted k (get counts k 0))))))
  (when active (table/to-struct (merge counted later))))

(defn capability-events
  ```The capability events a session whose `counts` these are emits as it
  ends, as {:before [[name props] ...] :after [...]}: around `agent session
  ended`, in the catalog's emission order, only those with a count.```
  [counts session-id]
  (defn of [rules]
    (seq [r :in rules :let [p (event-properties r counts session-id)] :when p] [(r :name) p]))
  {:before (of catalog/capability-events-before-session-end)
   :after (of catalog/capability-events-after-session-end)})
