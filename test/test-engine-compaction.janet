# Ported from pa-core session_engine/compaction_threshold_tests.rs,
# compaction_carry_tests.rs and compaction_files_tests.rs, with the
# background summary's adoption (compaction_background.rs).
(use ./harness)
(import ../src/compaction :as compaction)
(import ../src/engine/compaction-carry :as carry)
(import ../src/engine/compaction-files :as files)
(import ../src/engine/compaction-refill :as refill)
(import ../src/agent :as agent)
(import ../src/types :as types)
(import ../src/ai/models :as models)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-compaction-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

# ------------------------------------------------------------------
# Thresholds

(defn thresholds [settings cases]
  (map (fn [[window output]]
         (def t (compaction/threshold window output settings))
         [t (compaction/should-compact? t window output settings)
          (compaction/should-compact? (inc t) window output settings)])
       cases))

(deftest default-percentage-preserves-the-current-threshold-and-strict-boundary
  (is= @[[996147 false true] [81920 false true] [111616 false true] [0 false false]]
       (thresholds {} [[1048576 32000] [131072 32768] [128000 0] [0 0]])))

(deftest custom-percentages-obey-both-ceilings-as-model-limits-change
  (def models [[1048576 32000] [131072 32768] [65536 32000]])
  (is= @[@[92769 78980 17152] @[524288 78980 17152] @[655360 81920 17152]
         @[838860 81920 17152] @[996147 81920 17152] @[1000192 81920 17152]]
       (map (fn [percent]
              (map |(compaction/threshold ($ 0) ($ 1) {:threshold-percent percent}) models))
            [1 50 62.5 80 95 100])))

(deftest invalid-runtime-percentages-fall-back-without-losing-headroom
  (each p [0 -1 100.01 math/nan math/inf (- math/inf)]
    (is= [996147 81920] [(compaction/threshold 1048576 32000 {:threshold-percent p})
                         (compaction/threshold 131072 32768 {:threshold-percent p})]))
  (is= [94208 0] [(compaction/threshold 131072 32768 {:threshold-percent 100 :reserve-tokens 1})
                  (compaction/threshold 4000 32000 {:threshold-percent 100 :reserve-tokens 1})])
  (is (not (compaction/should-compact? 1000000 1048576 32000 {:enabled false}))))

(deftest low-percentages-leave-room-for-what-a-compaction-retains-and-both-summaries
  (each p [1 5 10]
    (is= [@[[78369 false true]] 17152]
         [(thresholds {:threshold-percent p} [[128000 16384]])
          (compaction/threshold 65536 32000 {:threshold-percent p})])))

(deftest background-compaction-is-due-between-the-soft-and-the-effective-threshold
  (def bg {:background-percent 80})
  (is= @[false true true false false]
       (map (fn [[tokens settings]] (truthy? (compaction/background-due? tokens 128000 0 settings)))
            [[89292 bg] [89293 bg] [111616 bg] [111617 bg] [100000 {}]])))

# ------------------------------------------------------------------
# Carry

(defn user [text] {:role :user :text text})
(defn cell [id code] {:role :assistant :text "" :calls [{:id id :code code}]})
(defn result [id &opt error] {:role :tool :id id :text (if error (string "error: " error) "nil") :error (when error true)})
(defn whole [text] {:text text :form "whole"})

(def test-log "running 2 tests\ntest a ... ok\nthread 'b' panicked at src/lib.rs:3:5:\nassertion failed: x\n\nwarning: noise\ntest result: FAILED. 1 passed; 1 failed")

(deftest carried-state-is-merged-from-the-previous-state-the-span-and-the-live-work
  (def previous {:user-messages [(whole "Only edit crates/net.")
                                 {:text "Prefer small commits." :form "excerpt"}
                                 {:text "Never run `cargo update`." :form "excerpt"}]
                 :goal "an old goal" :open-todos [{:id "9" :text "an old todo" :status "pending"}]
                 :last-failure {:command "(run-old)" :error "old"}})
  (def span [(user "Fix the retry loop. Don't add dependencies!\n- You must keep 3 attempts.\nShould we keep it?")
             (user "never run `cargo update`")
             (user "<skill name=\"lint\" location=\"/s/lint.md\">\nAlways lint first.\n</skill>\n<file name=\"a.md\">\nYou must not read this.\n</file>\nRun the lint skill.")
             {:role :user :custom "todo_reminder" :text "[todo] not the user's words"}
             (cell "c1" "(run-old)") (result "c1")
             (cell "c3" `(bash "cargo test -p net")`) (result "c3" test-log)
             (cell "c2" `(fs-edit "a.rs" "x" "y")`) (result "c2" "fs-edit: old text not found in a.rs")
             (cell "c4" `(bash "cargo test -p net")`) (result "c4")])
  (def goal @{:status "active" :objective "Fix the zero-delay retry"})
  (def todos [{:id "1" :text "Reproduce" :status "done"}
              {:id "2" :text "Make the test pass" :status "in_progress"}
              {:id "3" :text "Add a tracing span" :status "pending"}])
  (is= {:user-messages [(whole "Run the lint skill.")
                        (whole "never run `cargo update`")
                        (whole "Fix the retry loop. Don't add dependencies!\n- You must keep 3 attempts.\nShould we keep it?")
                        (whole "Only edit crates/net.")
                        {:text "Prefer small commits." :form "excerpt"}]
        :goal "Fix the zero-delay retry"
        :open-todos [(todos 1) (todos 2)]
        :last-failure {:command `(fs-edit "a.rs" "x" "y")` :error "fs-edit: old text not found in a.rs"}}
       (carry/carry previous span goal todos 200000))
  # The failing test run is the newest failure until its cell passes.
  (is= {:command `(bash "cargo test -p net")`
        :error "thread 'b' panicked at src/lib.rs:3:5:\nassertion failed: x\ntest result: FAILED. 1 passed; 1 failed"}
       ((carry/carry nil (slice span 0 8) nil nil 200000) :last-failure)))

(deftest carried-user-messages-keep-the-newest-within-the-window-budget
  (def oversized (string (string/repeat "Some context. " 40) "Never touch the lockfile. Thanks."))
  (def span (map user [(string/repeat "o" 60) "Use tabs in this repo." oversized
                       (string/repeat "z" 300) (string/repeat "q" 500)]))
  (is= [(whole (string/repeat "z" 300)) {:text "Never touch the lockfile." :form "excerpt"}
        (whole "Use tabs in this repo.")]
       ((carry/carry nil span nil nil 1000) :user-messages)))

(deftest a-previous-summary-is-summarized-without-its-carried-blocks
  (def state {:user-messages [(whole "Use tabs.")] :goal "ship"})
  (is= "the summary" (carry/strip (string "the summary" (carry/render state)))))

# ------------------------------------------------------------------
# The files read again

(deftest the-files-the-cut-away-cells-used-last-are-read-again
  (spit (string tmp "/a.txt") "alpha\n")
  (spit (string tmp "/b.txt") "beta\n")
  (def before [(cell "c1" `(fs-read "a.txt")`) (result "c1")
               (cell "c2" `(do (fs-read "c.txt") (fs-write "b.txt" "beta\n"))`) (result "c2")
               (cell "c3" `(fs-read "gone.txt")`) (result "c3")])
  (def kept [(cell "c4" `(fs-read "c.txt")`) (result "c4")])
  # Newest first, a write before the same cell's reads; what the kept tail reads is skipped.
  (def paths (files/recent-paths before kept))
  (is= @["gone.txt" "b.txt" "a.txt"] paths)
  (is= (string "[recent-files]\n\nThe files your eval cells read or edited last before the compaction, newest first, read again from disk after it. They are current while a file stays as shown here."
               "\n\n== b.txt\nbeta\n\n\n== a.txt\nalpha\n\n\n- gone.txt: not read again (no such file).")
       (files/row-text paths tmp 128000)))

# ------------------------------------------------------------------
# In a session

(def small ((models/register {:id "faux-compaction" :provider :faux :context 10000 :max-output 100
                              :input-price 0 :output-price 0}) :id))

(deftest a-background-summary-started-at-a-turn-end-is-adopted-when-due
  # A 10,000-token window with nothing reserved compacts past 2,051 tokens;
  # the summary starts in the background past 85% of that (1,743).
  (def events @[])
  (def big (string/repeat "x" 4000))
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp) :model small :compact-keep-tokens 50
            :compact-reserve-tokens 0 :compact-threshold 0.01 :compact-background-percent 85
            :on-event |(when (= ($ :type) :compaction) (array/push events ($ :phase)))
            :script @[{:text "first answer"} {:text "BACKGROUND-SUMMARY"} {:text "second answer"}]}))
  (defer (agent/close-session s)
    # The conversation alone is measured (no system prompt).
    (put s :system "")
    (array/concat (s :messages) [(user big) {:role :assistant :text "ok" :calls []}
                                 (user big) {:role :assistant :text "ok" :calls []}])
    (agent/run-turn s "hi")
    (is= @[:background-start] events)
    # The next prompt passes the threshold: the compaction takes the summary
    # the background run wrote, with no request of its own.
    (is= {:text "second answer" :steps 1 :stop :answered} (agent/run-turn s (string/repeat "y" 800)))
    (is= @[:background-start :background-used :start :end] events)
    (is (string/has-prefix? (string compaction/summary-prefix "BACKGROUND-SUMMARY") (get-in s [:messages 0 :text])))))

# ------------------------------------------------------------------
# The refill guard (compaction_refill.rs)

(deftest the-second-rapid-refill-in-a-row-stops-compaction
  (def guard (refill/make-guard))
  (is= @[nil nil nil nil :rapid-refill] (map |(refill/before-compaction guard $) [nil 2 9 3 1])))

(deftest the-second-compaction-in-a-row-left-over-the-threshold-stops
  (def guard (refill/make-guard))
  (is= @[nil nil nil :still-over-threshold] (map |(refill/after-compaction guard $) [true false true true])))

(deftest a-turn-whose-compactions-cannot-reduce-the-context-ends-with-the-outcome
  # The kept tail (5,000 tokens) alone passes the 5,804-token threshold.
  (def big (string/repeat "x" 8000))
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp) :model small :compact-keep-tokens 5000
            :compact-reserve-tokens 0 :compact-threshold 0.01
            :script @[{:text "S1"} {:code "(+ 1 1)"} {:text "S2"} {:text "never"}]}))
  (defer (agent/close-session s)
    (put s :system "")
    (each _ (range 8) (array/concat (s :messages) [(user big) {:role :assistant :text "ok" :calls []}]))
    (is= {:text (refill/messages :still-over-threshold) :steps 2 :stop :context-unreducible}
         (agent/run-turn s "go"))
    (is= refill/custom-type ((last (s :messages)) :custom))
    (is= 1 (length (s :script)))))

(os/execute ["rm" "-rf" tmp] :p)
(report)
