# The harness metrics on `agent run completed` and the run totals on `agent
# session ended` (`pa-core` `session_engine/run_metrics`, its
# `telemetry/tests/run_metrics.rs`): the meter folds the engine's events, and
# a session's runs reach the sinks with them.
(use ./harness)
(import ../src/telemetry/run_metrics :as run-metrics)
(import ../src/engine/cache-prefix :as cache-prefix)
(import ../src/agent :as agent)
(import ../src/types :as types)
(import ../src/runtime/runtime :as runtime)
(import ../src/telemetry :as tm)
(import ../src/runtime/rpc :as rpc)
(import ../src/runtime/bus :as bus)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-runmetrics-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(deftest the-meter-folds-requests-cells-retries-and-compactions
  # A request that reads back from the cache, an eval cell of 0.7 s, a
  # retried rate limit, a compaction, then the answering request.
  (def m (run-metrics/start 10))
  (run-metrics/note m {:type :call :id "c1" :code "(+ 1 2)"} 10.2)
  (run-metrics/note m {:type :model-request :usage {:input 100 :output 20 :cache-read 0 :cache-write 4000}
                       :cost 0.01 :seconds 0.5} 10.5)
  (run-metrics/note m {:type :result :id "c1" :result {:status :ok :value "3"}} 11.2)
  (run-metrics/note m {:type :retry :attempt 1 :delay 1.5 :error "https://x returned 429: slow down"} 11.3)
  (run-metrics/note m {:type :compaction :phase :start} 11.35)
  (run-metrics/note m {:type :compaction :phase :end :replaced 3} 11.4)
  (run-metrics/note m {:type :text :delta "do"} 11.6)
  (run-metrics/note m {:type :text :delta "ne"} 11.75)
  (run-metrics/note m {:type :model-request :usage {:input 3000 :output 30 :cache-read 1000 :cache-write 100}
                       :cost 0.02 :seconds 0.9} 12)
  (is= {:model_call_count 3 :successful_model_call_count 2 :model_error_count 1 :retry_count 1
        :error_rate_limit_count 1
        :model_latency_ms 1400 :max_model_latency_ms 900
        :tool_call_count 1 :tool_error_count 0 :eval_cell_count 1 :eval_cell_duration_ms 700
        :input_tokens 3100 :output_tokens 50 :cache_read_tokens 1000 :cache_write_tokens 4100 :total_tokens 8250
        :compaction_count 1 :background_compaction_started_count 0 :background_compaction_used_count 0
        :background_compaction_discarded_count 0 :stub_compaction_count 0 :idle_compaction_count 0
        :fast_model_summary_count 0
        :first_model_event_ms 200 :visible_ttft_ms 1600 :run_to_first_text_ms 1600
        :cache_hit_percent (* 100 (/ 1000 8200))
        :usage_complete true :estimated_cost_usd 0.03
        :end_reason "stop"
        # The run's timing aggregates: the cells' time, the retry's wait, the
        # compaction's, the longest gap between stream events (across
        # requests, as pa-core's: the first request's call to the answer's
        # first text), the median request, its place.
        :tool_duration_ms 700 :retry_wait_ms 1500 :compaction_duration_ms 50 :max_stream_gap_ms 1400
        :model_latency_p50_ms 500 :run_index 2
        # The eval tool's aggregates, and the counts of what this run did not meet.
        :tool_scheme_call_count 1 :tool_scheme_error_count 0 :tool_scheme_duration_ms 700
        :tool_scheme_max_duration_ms 700
        :native_compaction_count 0 :loop_guard_trip_count 0 :loop_guard_retry_count 0
        :loop_guard_tool_repeat_nudge_count 0 :output_limit_continuation_count 0
        :stalled_reply_recovery_count 0 :stream_drop_continuation_count 0
        :cache_prefix_break_count 0 :cache_prefix_break_bytes 0}
       (run-metrics/finish m :outcome "success" :stop :answered :final-text "done" :run-index 2)))

(deftest the-meter-counts-reasoning-guards-continuations-cache-breaks-and-compaction-fill
  # pa-core's run half: the first reasoning, the stream loop guard's cut and
  # its retry, the repeated-cell nudge, the guided continuations, a request
  # that changed the previous prefix, the provider's cache read falling
  # behind the previous prompt (the session's baseline, kept across runs), and
  # a native compaction at half the window, which resets that baseline.
  (def baseline @{})
  (def earlier (run-metrics/start 0 baseline))
  (run-metrics/note earlier {:type :model-request :provider "anthropic" :model "m" :window 100000
                             :usage {:input 10 :output 10 :cache-read 0 :cache-write 5000} :seconds 0} 1)
  (def m (run-metrics/start 10 baseline))
  (run-metrics/note m {:type :thinking :delta "hm"} 10.25)
  (run-metrics/note m {:type :retry :attempt 1 :delay 0 :error "stream stopped (repetition_loop)"} 10.3)
  (run-metrics/note m {:type :model-request :provider "anthropic" :model "m" :window 100000
                       :usage {:input 2000 :output 10 :cache-read 3000 :cache-write 0} :seconds 0} 10.4)
  (run-metrics/note m {:type :tool-repeat-nudge} 10.5)
  (run-metrics/note m {:type :continuation :kind :continue-after-output-limit} 10.6)
  (run-metrics/note m {:type :continuation :kind :continue-after-stalled-reply} 10.6)
  (run-metrics/note m {:type :continuation :kind :continue-after-stream-drop} 10.6)
  (run-metrics/note m {:type :cache-prefix-break :bytes 120} 10.7)
  (run-metrics/note m {:type :model-request :provider "anthropic" :model "m" :window 100000
                       :usage {:input 40000 :output 10000 :cache-read 0 :cache-write 0} :seconds 0} 10.8)
  (run-metrics/note m {:type :compaction :phase :start} 10.9)
  (run-metrics/note m {:type :compaction :phase :end :replaced 4 :native true} 11)
  (run-metrics/note m {:type :model-request :provider "anthropic" :model "m" :window 100000
                       :usage {:input 100 :output 10 :cache-read 0 :cache-write 0} :seconds 0} 11.1)
  (def r (run-metrics/finish m :outcome "success" :stop :answered :final-text "ok"))
  (is= {:first_reasoning_ms 250 :loop_guard_trip_count 1 :loop_guard_retry_count 1
        :loop_guard_tool_repeat_nudge_count 1 :output_limit_continuation_count 1
        :stalled_reply_recovery_count 1 :stream_drop_continuation_count 1
        :cache_prefix_break_count 1 :cache_prefix_break_bytes 120
        # Two compared requests (the third came after the compaction), two
        # breaks: 3000 read under 5010 sent, then none of 5000 read.
        :cache_read_break_count 2 :native_compaction_count 1
        :compaction_context_percent_min 50 :compaction_context_percent_max 50}
       (table/to-struct (tabseq [k :in [:first_reasoning_ms :loop_guard_trip_count :loop_guard_retry_count
                                        :loop_guard_tool_repeat_nudge_count :output_limit_continuation_count
                                        :stalled_reply_recovery_count :stream_drop_continuation_count
                                        :cache_prefix_break_count :cache_prefix_break_bytes
                                        :cache_read_break_count :native_compaction_count
                                        :compaction_context_percent_min :compaction_context_percent_max]]
                          k (r k)))))

(deftest a-sessions-turn-sends-the-guard-and-prefix-events-the-meter-counts
  # The engine's seams (engine/turn): a stream the loop guard cut, retried
  # with the nudge on the prompt's row (which changes the prefix the cut
  # request sent, and the request after it changes it back), then a cell
  # repeated three rounds in a row.
  (def m (run-metrics/start (os/clock :monotonic)))
  (def looped "provider: Model output started repeating itself (repetition_loop): \"again\" x40; cut after 4096 streamed bytes")
  (def s (agent/open-session {:scope (types/make-scope :cwd tmp) :retry-base 0.001
                              :on-event |(run-metrics/note m $ (os/clock :monotonic))
                              :script @[@{:error looped} {:code "(+ 1 1)"} {:code "(+ 1 1)"} {:code "(+ 1 1)"}
                                        {:text "ok"}]}))
  (defer (agent/close-session s)
    (agent/run-turn s "poll"))
  (def r (run-metrics/finish m :outcome "success" :stop :answered :final-text "ok"))
  (is= {:loop_guard_trip_count 1 :loop_guard_retry_count 1 :loop_guard_tool_repeat_nudge_count 1
        :cache_prefix_break_count 2 :tool_scheme_call_count 3}
       (table/to-struct (tabseq [k :in [:loop_guard_trip_count :loop_guard_retry_count
                                        :loop_guard_tool_repeat_nudge_count :cache_prefix_break_count
                                        :tool_scheme_call_count]]
                          k (r k)))))

(deftest only-a-changed-unit-breaks-the-previous-prefix
  # pa-core cache_prefix's test: appending, repeating or sending a prefix of
  # the previous request breaks nothing; a changed unit breaks the previous
  # request from it to its end.
  (defn request [system texts] (cache-prefix/units system (map |{:role :user :text $} texts)))
  (def previous (request "system" ["a" "b" "c"]))
  (def message ((request "" ["a"]) 1))
  (is= @[nil nil nil (* 2 (message 1)) (+ (length "system") (* 3 (message 1)))]
       (map |(cache-prefix/broken-bytes previous (request ;$))
            [["system" ["a" "b" "c" "d"]] ["system" ["a" "b" "c"]] ["system" ["a" "b"]]
             ["system" ["a" "B" "c" "d"]] ["system 2" ["a" "b" "c"]]])))

(deftest a-failed-runs-last-request-counts-with-its-category-and-subtype
  (def m (run-metrics/start 0))
  (def r (run-metrics/finish m :outcome "error" :error "https://x returned 401: bad key"))
  (is= {:model_call_count 1 :model_error_count 1 :error_authentication_count 1 :end_reason "error"
        :error_subtype "authentication_rejected" :error_category "authentication"}
       (table/to-struct (tabseq [k :in [:model_call_count :model_error_count :error_authentication_count
                                        :end_reason :error_subtype :error_category]]
                          k (r k)))))

(deftest a-failed-cell-counts-as-a-tool-error
  (def m (run-metrics/start 0))
  (run-metrics/note m {:type :result :id "c1" :result {:status :error :error "boom"}} 0.25)
  (run-metrics/note m {:type :result :id "c2" :result {:status :ok :value "1"}} 0.5)
  (is= [2 1 500] (let [r (run-metrics/finish m :outcome "success" :stop :answered :final-text "x")]
                   [(r :tool_call_count) (r :tool_error_count) (r :eval_cell_duration_ms)])))

(deftest an-empty-final-answer-ends-as-empty
  (def m (run-metrics/start 0))
  (run-metrics/note m {:type :model-request :usage {:input 1 :output 0 :cache-read 0 :cache-write 0} :seconds 0} 0)
  (is= "empty" ((run-metrics/finish m :outcome "success" :stop :answered :final-text "") :end_reason)))

(deftest a-sessions-runs-carry-their-metrics-and-the-session-its-totals
  (def sunk (ev/chan 64))
  (def sink {:name "test" :send (fn [_ events] (each e events (ev/give sunk e)) :sent)})
  (def dir (string tmp "/rt"))
  (os/mkdir dir)
  (def rt (runtime/make-runtime dir :telemetry-sinks [sink]))
  (runtime/open-session rt "m1" {:create true :cwd tmp :model "faux"
                                 :script @[{:code "(+ 1 2)" :usage {:input 10 :output 5 :cache-read 30}}
                                           {:text "three" :usage {:input 2 :output 3}}
                                           {:text "again" :usage {:input 1 :output 1}}]})
  (runtime/wait-task rt ((runtime/prompt rt "m1" "go") :id) 10)
  (runtime/wait-task rt ((runtime/prompt rt "m1" "more") :id) 10)
  (runtime/stop-session rt "m1")
  (tm/flush (rt :telemetry))
  (def runs @[])
  (var ended nil)
  (while (pos? (ev/count sunk))
    (def e (ev/take sunk))
    (case (e :name)
      "agent run completed" (array/push runs (e :properties))
      "agent session ended" (set ended (e :properties))))
  (defn pick [props ks] (table/to-struct (tabseq [k :in ks] k (props k))))
  (is= @[{"model_call_count" 2 "eval_cell_count" 1 "tool_call_count" 1 "input_tokens" 12 "output_tokens" 8
          "cache_read_tokens" 30 "total_tokens" 50 "end_reason" "stop" "run_index" 1}
         {"model_call_count" 1 "eval_cell_count" 0 "tool_call_count" 0 "input_tokens" 1 "output_tokens" 1
          "cache_read_tokens" 0 "total_tokens" 2 "end_reason" "stop" "run_index" 2}]
       (map |(pick $ ["model_call_count" "eval_cell_count" "tool_call_count" "input_tokens" "output_tokens"
                      "cache_read_tokens" "total_tokens" "end_reason" "run_index"])
            runs))
  (is= {"prompt_count" 2 "run_count" 2 "successful_run_count" 2 "failed_run_count" 0 "tool_call_count" 1
        "model_call_count" 3 "input_tokens" 13 "output_tokens" 9 "total_tokens" 52 "terminal_outcome" "success"}
       (pick ended ["prompt_count" "run_count" "successful_run_count" "failed_run_count" "tool_call_count"
                    "model_call_count" "input_tokens" "output_tokens" "total_tokens" "terminal_outcome"]))
  (runtime/shutdown rt))

(deftest an-aborted-run-ends-cancelled-and-counts-as-aborted
  # The aborted run is the catalog's `cancelled`, never an error.
  (def sunk (ev/chan 64))
  (def sink {:name "test" :send (fn [_ events] (each e events (ev/give sunk e)) :sent)})
  (def dir (string tmp "/abort"))
  (os/mkdir dir)
  (def rt (runtime/make-runtime dir :telemetry-sinks [sink]))
  (runtime/open-session rt "a1" {:create true :cwd tmp :model "faux"
                                 :script @[{:code `(ask "Proceed?")`} {:text "ok"}]})
  (def sub (bus/subscribe (rt :bus) "agent/a1/stream"))
  (rpc/dispatch rt (rpc/make-conn (fn [_] nil)) {:id 1 :method "session.attach" :params {:id "a1" :userQuestions true}})
  (runtime/prompt rt "a1" "go")
  # The run is under way once its question is open.
  (ev/with-deadline 10
    (while (not= "question_open" (get-in (ev/take (sub :chan)) [:data :type]))))
  (runtime/abort rt "a1")
  (runtime/stop-session rt "a1")
  (tm/flush (rt :telemetry))
  (def seen @{})
  (while (pos? (ev/count sunk))
    (def e (ev/take sunk))
    (put seen (e :name) (e :properties)))
  (defn pick [props ks] (table/to-struct (tabseq [k :in ks] k (props k))))
  (is= {"outcome" "aborted" "terminal_outcome" "cancelled" "stop_reason" "aborted" "end_reason" "aborted"}
       (pick (seen "agent run completed") ["outcome" "terminal_outcome" "stop_reason" "end_reason"]))
  (is= {"run_count" 1 "aborted_run_count" 1 "failed_run_count" 0 "successful_run_count" 0}
       (pick (seen "agent session ended") ["run_count" "aborted_run_count" "failed_run_count" "successful_run_count"]))
  (runtime/shutdown rt))

(os/execute ["rm" "-rf" tmp] :p)
(report)
