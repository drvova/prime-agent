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
   # The step budget's (kernel/scheduler) and the reference's (kernel/api_help).
   "step_budget.fact"
   (fn [p] [[(case (p :kind)
               :exhausted "cell_step_budget_exhausted_count"
               :changed "cell_step_budget_changed_count"
               (errorf "step budget fact %v is not counted" (p :kind))) 1]])
   "api_help.fact"
   (fn [p] (case (p :kind)
             :help [["api_help_count" 1]]
             :found [["api_search_count" 1]]
             :missed [["api_search_count" 1] ["api_search_miss_count" 1]]
             (errorf "api-help fact %v is not counted" (p :kind))))
   # Edit-then-check's (kernel/edit_checks): a clean, finding or failed check
   # also counts as a run; a late or skipped one does not.
   "edit_check.fact"
   (fn [p] (case (p :outcome)
             :clean [["edit_check_run_count" 1]]
             :found [["edit_check_run_count" 1] ["edit_check_found_count" 1]]
             :failed [["edit_check_run_count" 1] ["edit_check_failed_count" 1]]
             :late [["edit_check_late_count" 1]]
             :skipped [["edit_check_skipped_count" 1]]
             (errorf "edit check outcome %v is not counted" (p :outcome))))
   # A finished `rlm-spawn :approaches` run's (kernel/hypotheses).
   "hypotheses.record"
   (fn [p] [["hypotheses_run_count" 1] ["hypotheses_approach_count" (p :approaches)]
            ["hypotheses_passed_count" (p :passed)]
            ["hypotheses_no_winner_count" (if (p :winner) 0 1)]])
   # `(session-info "reload")`'s (src/skill_reload.janet).
   "repl.reload" (fn [p] [["repl_reload_count" 1] ["repl_reload_skills_added_count" (p :added)]])
   # The automatic refine rounds' (engine/refine_flight): a review by what
   # armed it, and each review or pass request by how it went out.
   "auto_refine.review"
   (fn [p] [[(if (= (p :trigger) :compaction) "auto_refine_compact_review_count" "auto_refine_turn_review_count") 1]
            ["auto_refine_every_turn_review_count" (if (p :every-turn) 1 0)]])
   "auto_refine.round"
   (fn [p] [[(if (p :forked) "auto_refine_shared_prefix_round_count" "auto_refine_standalone_round_count") 1]])
   # The session engine's own: `better`'s (engine/better) and a brief scaled
   # to the delegation bound.
   "better.fact"
   (fn [p]
     (unless (index-of (p :fact) ["run" "completed" "cancelled" "failed" "sent_as_is" "edited" "discarded"
                                  "brief_run" "brief_unchanged" "verification_pass" "check_round"
                                  "check_passed" "check_failed"])
       (errorf "better fact %v is not counted" (p :fact)))
     [[(string "better_" (p :fact) "_count") 1]])
   # A command on the built-in shell (pa-core's note_shell_run).
   "shell.fact"
   (fn [p] [["builtin_shell_command_count" 1]
            ["builtin_shell_in_process_count" (p :in-process)]
            ["builtin_shell_spawned_count" (p :spawned)]
            ["builtin_shell_handed_over_count" (p :handed-over)]
            ["builtin_shell_unavailable_count" (p :unavailable)]])
   "rlm.depth_scaled_brief" (fn [_] [["rlm_depth_scaled_brief_count" 1]])
   # The web tools' (pa-core's note_web_crawl, note_web_capture,
   # note_web_extract and note_web_automate).
   "web.crawl"
   (fn [p] [["web_crawl_count" 1]
            [(case (p :mode) :render "web_crawl_rendered_count" :smart "web_crawl_smart_count" "web_crawl_plain_count") 1]
            (if (p :pages) ["web_crawl_page_count" (p :pages)] ["web_crawl_failed_count" 1])
            ["web_crawl_identity_count" (if (p :identity) 1 0)]
            ["web_crawl_warc_count" (if (p :warc) 1 0)]
            ["web_crawl_transformed_count" (if (p :shaped) 1 0)]
            ["web_crawl_extract_count" (if (p :extracted) 1 0)]
            ["web_crawl_session_cookie_count" (if (p :session-cookies) 1 0)]
            ;(if (p :automate-calls)
               [["web_crawl_automate_count" 1] ["web_crawl_automate_model_call_count" (p :automate-calls)]]
               [])
            ["web_crawl_max_ms" (p :ms) :max]])
   "web.capture"
   (fn [p] [(if (= (p :kind) "pdf") ["web_pdf_count" 1] ["web_screenshot_count" 1])
            ["web_screenshot_marked_count" (if (and (not= (p :kind) "pdf") (p :marks)) 1 0)]
            ["web_capture_failed_count" (if (p :ok) 0 1)]
            ["web_capture_session_cookie_count" (if (p :session-cookies) 1 0)]])
   # `web-read :select`'s (pa-core's note_web_extract).
   "web.extract" (fn [p] [["web_extract_count" 1] ["web_extract_failed_count" (if (p :ok) 0 1)]])
   "web.automate"
   (fn [p] (if (p :refused)
             [["web_automate_refused_count" 1]]
             [["web_automate_count" 1] ["web_automate_failed_count" (if (p :ok) 0 1)]
              ["web_automate_step_count" (p :steps)] ["web_automate_model_call_count" (p :calls)]]))})

(defn note
  ```Fold kernel fact `name` (with `props`) into a session's `counts`: each
  property adds, or with `:max` keeps the largest; a fact with no
  properties is an error naming it.```
  [counts name props]
  (def f (or (fact-properties name) (errorf "kernel fact %s has no telemetry properties" name)))
  (each [k n how] (f props)
    (put counts k (if (= how :max) (max (get counts k 0) n) (+ (get counts k 0) n)))))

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
