# End-to-end benchmarks of the native omp, run with the pinned Janet CLI (v1.43.1):
#
#   janet omp/bench/bench.janet omp --agent omp-ts=/path/to/omp --agent omp-native=/path/to/omp-bin \
#       [--reps 10] [--out /tmp/omp-bench] [--only startup,oneshot,tasks,edits,resume,compact,subagents] \
#       [--tasks edit,multi] [--cases NAME,...] [--timeout 120] [--net isolated|host] [--time GNU-TIME|none]
#   janet omp/bench/bench.janet rust [--rust /path/prime-agent] --port LABEL=/path/omp-bin ... \
#       [--reps 5] [--tasks hello,read,...] [--concurrency 8] [--conc-task multi] \
#       [--conc-latency-ms 100] [--out /tmp/bench-run] [--timeout 300] [--net ...] [--time ...]
#   janet omp/bench/bench.janet --serve PORT LOG [LATENCY_MS]     # the model server alone
#
# `omp`: original OMP (TypeScript/Bun) against the native omp (bench/RESULTS-omp.md).
# `rust`: the Rust prime-agent against the native `run` command with eval cells
# (bench/RESULTS.md); the port's budgets derive from the Rust runs (without --rust, only
# correctness is judged).
#
# One scripted model server (core.janet `serve`, task sets as data in tasks.janet), one
# runner: each run gets a minimal environment (no provider keys) and an isolated HOME under
# --out; the only model is the loopback server, a deterministic OpenAI Chat Completions
# (SSE) endpoint that replays each task's scripted tool calls and logs every request. By
# default the harness re-executes itself inside `unshare -rn` (loopback only). Peak RSS and
# CPU come from GNU time (`--time`, /usr/bin/time or `time` on PATH; BusyBox time also works),
# else (or with `--time none`) from /proc samples; tree RSS is sampled from /proc every 5 ms.
# Nothing outside --out is written (except a probe file in /tmp, removed at once).
#
# OMP scenarios:
#   startup    `--version`, `--help`; cold = fresh HOME, warm = reused HOME
#   oneshot    `hello`: one prompt, one answer (cold and warm HOME)
#   tasks      `edit` (4 turns) and `multi` (8 turns) tool tasks: wall, per-tool gaps, RSS,
#              request bytes (first request split into system / tools / messages)
#   edits      editing accuracy: tasks/edit-cases, each a read then one scripted edit
#              (replace and hashline mode); the file must end byte-for-byte as expected; the
#              tool results are recorded per agent (OUT/edits.md)
#   resume     an `edit` run, then `omp -c -p` in the same directory: latency of continuing,
#              and the continued request must carry the earlier history
#   compact    ten 6 KB reads on `bench-small` (32k window), compaction.asyncEnabled false:
#              the history must shrink mid-task and the task still finish. compact-async:
#              the same with OMP's default settings
#   subagents  one `task` call with three children that each run `sleep 1`, then `wait` and
#              an answer; child overlap from the server log
# Every OMP-suite request must carry `Authorization: Bearer bench-local-dummy`. Writes
# OUT/results.json, OUT/summary.md, OUT/tokens.md, OUT/edits.md; exits 1 if any run is
# incorrect (edit cases count separately: their accuracy is the result, not a failure).

(import ../agent/json :prefix "")
(import ./core :prefix "")
(import ./tasks :as tasks)

(def here (let [f (os/realpath (dyn :current-file))] (string/slice f 0 (last (string/find-all "/" f)))))
(def script (string here "/bench.janet"))
(def native-root (string/slice here 0 (last (string/find-all "/" here)))) # omp/: agent/ sources
(def small-model tasks/small-model)

# ------------------------------------------------------------ agents
# The single table of CLI kinds: command templates per scenario ({prompt} {session} {ws}
# {model} {steps} are filled per run) and setup(home port edit-mode compaction) -> env.

(defn- base-env [home]
  @{"PATH" (or (os/getenv "PATH") "/usr/bin:/bin") "HOME" home "TMPDIR" (string home "/tmp")
    "LANG" "C.UTF-8" "TERM" "dumb" "BENCH_KEY" "bench-local-dummy" "NO_COLOR" "1"})

(defn- omp-config
  "OMP's own configuration files, the same for both agents: models.yml (provider `bench`
  at the loopback server) and config.yml (edit mode, compaction; extra YAML lines under
  `compaction:`)."
  [home port edit-mode compaction]
  (def agent (string home "/.omp/agent"))
  (mkdirs agent)
  (def models (string/join (seq [[m w] :in [[model 131072] [small-model tasks/small-window]]]
                             (string "      - id: " m "\n        name: " m "\n        reasoning: false\n"
                                     "        input: [text]\n        contextWindow: " w "\n        maxTokens: 8192\n"))))
  (spit (string agent "/models.yml")
        (string "providers:\n  bench:\n    baseUrl: http://127.0.0.1:" port "/v1\n    apiKey: BENCH_KEY\n"
                "    api: openai-completions\n    models:\n" models))
  (spit (string agent "/config.yml")
        (string "edit:\n  mode: " edit-mode "\ncompaction:\n  keepRecentTokens: 2000\n" (or compaction "")))
  (base-env home))

(defn- omp-ts-setup [home port edit-mode compaction]
  # Offline/quiet knobs of docs/environment-variables.md. PI_STRICT_EDIT_MODE keeps a
  # settings-chosen hashline from adapting to the model.
  (merge (omp-config home port edit-mode compaction)
         {"PI_NO_TITLE" "1" "OTEL_SDK_DISABLED" "true" "DO_NOT_TRACK" "1" "PI_STRICT_EDIT_MODE" "1"
          "PI_NO_DESKTOP_NOTIFY" "1" "PI_DISABLE_LSPMUX" "1"}))

(defn- native-setup [home port edit-mode compaction &opt root]
  (def env (omp-config home port edit-mode compaction)) # the binary binds models.yml's apiKey
  # Native loads tree-sitter grammars at run time (block locators, edit preview context).
  (when-let [g (os/getenv "OMP_GRAMMAR_PATH")] (put env "OMP_GRAMMAR_PATH" g))
  (when root (put env "OMP_ROOT" root))
  env)

(defn- native-run-setup
  "The native `run` command: providers.jdn and a credential binding (the first OMP round,
  and the port in the Rust suite)."
  [home port &]
  (def data (string home "/omp-data"))
  (mkdirs data)
  (spit (string data "/providers.jdn")
        (string/format `[{:id :bench :protocol :openai-chat :endpoint "http://127.0.0.1:%d/v1" :credential "BENCH_KEY" :models {"%s" {:context 131072 :max-output 8192 :reasoning false}}}]`
                       port model))
  (merge (base-env home) {"OMP_DATA" data "OMP_CREDENTIAL_BINDINGS" (string "BENCH_KEY=http://127.0.0.1:" port)
                          "OMP_ROOT" native-root}))

(defn- rust-setup [home port &]
  (def dir (string home "/agent"))
  (mkdirs dir)
  (spit-json (string dir "/models.json")
             {:providers {:bench {:baseUrl (string "http://127.0.0.1:" port "/v1") :apiKey "BENCH_KEY"
                                  :api "openai-completions"
                                  :models [{:id model :contextWindow 131072 :maxTokens 8192 :reasoning false}]}}})
  (spit-json (string dir "/settings.json") {:defaultProvider "bench" :defaultModel model :telemetry {:enabled false}})
  (merge (base-env home) {"PRIME_AGENT_CODING_AGENT_DIR" dir "PI_OFFLINE" "1" "PRIME_AGENT_TELEMETRY" "0"
                          "DO_NOT_TRACK" "1"}))

(defn- beside-sources
  "The plain binary copied next to an `agent` link to the sources (the agent still runs from
  the embedded image): the workaround for an image binary that did not bind OMP's keys."
  [binary out]
  (def d (string out "/native-keyfix"))
  (mkdirs d)
  (os/execute ["cp" "-p" binary (string d "/omp")] :p)
  (unless (os/lstat (string d "/agent")) (os/symlink (string native-root "/agent") (string d "/agent")))
  (string d "/omp"))

(def- omp-ts-common ["--model" "bench/{model}" "--offline" "--no-title" "--no-lsp" "--no-pty" "--auto-approve"])
(def- six ["--tools" "read,edit,write,grep,glob,bash"])
(def- native {:setup native-setup :version ["--version"] :help ["--help"]
              :prompt ["-p" "--model" "bench/{model}" "{prompt}"]
              :resume ["-c" "-p" "--model" "bench/{model}" "{prompt}"]})

(def agents
  {"omp-ts" {:setup omp-ts-setup :version ["--version"] :help ["--help"]
             :prompt [;omp-ts-common "-p" "{prompt}"] :resume [;omp-ts-common "-c" "-p" "{prompt}"]}
   # Original OMP restricted to the six built-in file and shell tools.
   "omp-ts-6tools" {:setup omp-ts-setup :version ["--version"] :help ["--help"] :no-task-tool true
                    :prompt [;omp-ts-common ;six "-p" "{prompt}"] :resume [;omp-ts-common ;six "-c" "-p" "{prompt}"]}
   # Native omp on OMP's launch path and OMP's files: the embedded agent image; -src
   # compiles agent/ from source (OMP_ROOT=omp/); -6tools offers the same six tools.
   "omp-native" native
   "omp-native-6tools" (merge native {:no-task-tool true :prompt ["-p" "--model" "bench/{model}" ;six "{prompt}"]
                                      :resume ["-c" "-p" "--model" "bench/{model}" ;six "{prompt}"]})
   "omp-native-keyfix" (merge native {:prepare beside-sources})
   "omp-native-src" (merge native {:setup (fn [h p m c] (native-setup h p m c native-root))})
   # The native `run` command (first OMP round; the port in the Rust suite).
   "omp-native-run" {:setup native-run-setup :version ["--version"] :help ["--help"]
                     :prompt ["run" "--provider" "bench" "--model" model "--session" "{session}" "--steps" "{steps}" "{prompt}"]
                     :ask ["ask" "--socket" "{socket}" "--provider" "bench" "--model" model "--session" "{session}"
                           "--steps" "{steps}" "{prompt}"]
                     :serve ["serve" "--socket" "{socket}"]}
   # The Rust prime-agent (`pa-cli`), in JSON print mode.
   "rust" {:setup rust-setup :version ["--version"] :help ["--help"]
           :prompt ["--mode" "json" "--provider" "bench" "--model" model "--no-session" "--offline" "--no-skills"
                    "--no-context-files" "--cwd" "{ws}" "-p" "{prompt}"]}})

(defn- fill [template vars]
  (map (fn [a] (reduce (fn [s [k v]] (string/replace-all (string "{" k "}") (string v) s)) a (pairs vars)))
       template))

# ------------------------------------------------------------ shared runner

(var ctx @{})

(defn- run-measured [cmd cwd env dir]
  (measure cmd cwd env dir (ctx :timeout) :time-bin (ctx :time-bin)))

(defn- fresh-home [path kind &opt edit-mode compaction]
  (rmrf path)
  (mkdirs (string path "/tmp"))
  ((get-in agents [kind :setup]) path ((ctx :server) :port) (or edit-mode "replace") compaction))

(defn- fresh-dir [base]
  (rmrf base)
  (def ws (string base "/ws"))
  (mkdirs ws)
  ws)

(defn- evaluate
  "Problems of a run: model turns, every step's expected text, the final answer, the
  workspace check, the exit code, and (auth) the Authorization header."
  [task-name run-id main ws exit-code &opt auth]
  (def task (tasks/all task-name))
  (def steps (tasks/steps-of task run-id))
  (def problems @[])
  (unless (= (length main) (+ 1 (length steps)))
    (array/push problems (string/format "%d model turns, expected %d" (length main) (+ 1 (length steps)))))
  (eachp [i st] steps
    (when (and (st :expect) (< (+ i 1) (length main)))
      (def got (let [r ((main (+ i 1)) :last_result)] (if (string? r) r "")))
      (unless (string/find (st :expect) got)
        (array/push problems (string/format "step %d: expected %j in %j" (+ i 1) (st :expect)
                                            (string/slice got 0 (min 200 (length got))))))))
  (when (or (empty? main) (not= ((last main) :finish) "stop")) (array/push problems "no final answer"))
  (unless ((task :check) ws) (array/push problems "workspace content wrong"))
  (unless (= exit-code 0) (array/push problems (string "exit " exit-code)))
  (when auth
    (def bad (distinct (seq [r :in main :unless (= (r :auth) "Bearer bench-local-dummy")] (string (r :auth)))))
    (unless (empty? bad) (array/push problems (string "Authorization " (string/join (sorted bad) ", ")))))
  problems)

(defn- non-aux [recs] (filter |(not ($ :aux)) recs))

(defn- gaps-of [main]
  (seq [i :range [0 (- (length main) 1)]] (- ((main (+ i 1)) :t_recv) ((main i) :t_done))))

(defn- run-row [lbl scenario rep r recs problems &opt extra]
  (def main (non-aux recs))
  (def gaps (gaps-of main))
  (def first-rec (or (first recs) {}))
  (merge @{:agent lbl :scenario scenario :rep rep}
         r
         @{:turns (length main) :aux_requests (- (length recs) (length main))
           :req_bytes (sum (map |($ :body_bytes) recs))
           :first_req_bytes (first-rec :body_bytes) :system_bytes (first-rec :system_bytes)
           :tools_bytes (first-rec :tools_bytes) :messages_bytes (first-rec :messages_bytes)
           :tool_names (first-rec :tool_names)
           :startup_s (if (empty? recs) nil (- (first-rec :t_recv) (r :t0)))
           :tool_gap_s (median gaps) :step_gaps_s gaps
           :shutdown_s (if (empty? recs) nil (- (r :t1) ((last recs) :t_done)))
           :ok (empty? problems) :problems problems}
         (or extra {})))

# ------------------------------------------------------------ OMP suite

(defn- startup [lbl kind binary]
  (def rows @[])
  (def out (ctx :out))
  (def warm-home (string out "/" lbl "/warm-home"))
  (def warm-env (fresh-home warm-home kind))
  (each what [:version :help]
    (def cmd [binary ;(get-in agents [kind what])])
    (run-measured cmd (string out "/" lbl) warm-env (string out "/" lbl "/warmup"))
    (for rep 0 (ctx :reps)
      (each mode ["cold" "warm"]
        (def [home env] (if (= mode "cold")
                          (let [h (string out "/" lbl "/cold-home")] [h (fresh-home h kind)])
                          [warm-home warm-env]))
        (def r (run-measured cmd (string out "/" lbl) env (string out "/" lbl "/" what "-" mode "-" rep)))
        (put r :detached_rss_kb (reap-detached home))
        (array/push rows (merge @{:agent lbl :scenario (string "startup " what " " mode) :rep rep} r
                                @{:ok (not (nil? (index-of (r :exit) [0 (get-in agents [kind :usage-exit] 0)])))})))))
  rows)

(defn- home-env [lbl kind mode &opt edit-mode compaction]
  (def home (string (ctx :out) "/" lbl "/" mode "-home"))
  (when (= mode "cold") (fresh-home home kind))
  [home ((get-in agents [kind :setup]) home ((ctx :server) :port) (or edit-mode "replace") compaction)])

(defn- task-run [lbl kind binary task-name rep mode &opt edit-mode]
  (def run-id (string lbl "-" task-name "-" mode "-" rep))
  (def task (tasks/all task-name))
  (def base (string (ctx :out) "/" lbl "/runs/" run-id))
  (def ws (fresh-dir base))
  (write-files ws (merge tasks/omp-base-files (or (task :files) {})))
  (def [home env] (home-env lbl kind mode (or (task :mode) edit-mode) (task :compaction)))
  (def prompt-text (string "[bench:" task-name ":" run-id "] Do the benchmark task in this workspace."))
  (def cmd [binary ;(fill (get-in agents [kind :prompt])
                          {:prompt prompt-text :session (string "b" rep "-" task-name "-" mode) :ws ws
                           :model (or (task :model) model) :steps 24})])
  (def r (run-measured cmd ws env base))
  (put r :detached_rss_kb (reap-detached home))
  (def recs (records (ctx :server) run-id))
  (def problems (evaluate task-name run-id (non-aux recs) ws (r :exit) true))
  [(run-row lbl (string "task " task-name " " mode) rep r recs problems) recs ws])

(defn- first-call-args [rec]
  (get-in rec [:sent :tool_calls 0 :function :arguments]))

(defn- edit-case-run [lbl kind binary ecase rep]
  (def [mode name path] ecase)
  (def tname (tasks/edit-task-name mode name))
  (def [row recs ws] (task-run lbl kind binary tname rep "warm"))
  (def main (non-aux recs))
  (def task (tasks/all tname))
  (def got (tasks/content ws path))
  (merge-into row
              @{:scenario (string "edit " mode) :case name :file_ok (= got (task :expected))
                :file_unchanged (= got ((task :files) path)) :refusal (task :refusal)
                :read_result (when (> (length main) 1) ((main 1) :last_result))
                :edit_result (when (> (length main) 2) ((main 2) :last_result))
                :edit_sent (when (> (length main) 1) (first-call-args (main 1)))
                :file_after got})
  # Accuracy is the measurement; a run is "ok" when the agent completed the protocol.
  (put row :problems (filter |(not= $ "workspace content wrong") (row :problems)))
  (put row :ok (empty? (row :problems)))
  row)

(defn- resume-run [lbl kind binary rep]
  # `edit` in a fresh directory (not measured), then `-c -p` there: measured.
  (def [first-row _ ws] (task-run lbl kind binary "edit" (string "r" rep) "warm"))
  (def run-id (string lbl "-resume-" rep))
  (def base (string (ctx :out) "/" lbl "/runs/" run-id))
  (mkdirs base)
  (def [home env] (home-env lbl kind "warm"))
  (def prompt-text (string "[bench:resume:" run-id "] Check the setting again."))
  (def cmd [binary ;(fill (get-in agents [kind :resume]) {:prompt prompt-text :session "" :ws ws :model model})])
  (def r (run-measured cmd ws env base))
  (put r :detached_rss_kb (reap-detached home))
  (def recs (records (ctx :server) run-id))
  (def main (non-aux recs))
  (def problems (evaluate "resume" run-id main ws (r :exit) true))
  (unless (first-row :ok) (array/push problems (string "first run: " (string/join (first-row :problems) "; "))))
  (def carried (and (not (empty? main)) (index-of (string lbl "-edit-warm-r" rep) ((main 0) :tags))
                    (>= ((main 0) :n_results) 3)))
  (unless carried
    (array/push problems (string/format "history not carried (%d messages in the first request)"
                                        (if (empty? main) 0 ((main 0) :messages)))))
  (run-row lbl "resume -c" rep r recs problems @{:history_messages (when (not (empty? main)) ((main 0) :messages))}))

(defn- compact-run [lbl kind binary rep task]
  (def [row recs ws] (task-run lbl kind binary task rep "warm"))
  (def main (non-aux recs))
  (def aux (filter |($ :aux) recs))
  (def after (when (not (empty? aux))
               (def t ((last aux) :t_done))
               (when-let [x (find |(> ($ :t_recv) t) main)] (x :body_bytes))))
  (def spliced (truthy? (some identity (seq [[i x] :pairs main] (< (x :n_results) i))))) # history shrank
  (when (and (not spliced) (= task "compact")) (array/push (row :problems) "no compaction (the history never shrank)"))
  (merge-into row @{:scenario task :compacted spliced :ok (empty? (row :problems))
                    :peak_req_bytes (max 0 ;(map |($ :body_bytes) main)) :after_compact_bytes after
                    :summary_bytes (map |($ :body_bytes) aux) :main_bytes (map |($ :body_bytes) main)}))

(defn- subagent-run [lbl kind binary rep]
  (def [row recs ws] (task-run lbl kind binary "par" rep "warm"))
  (def run-id (string lbl "-par-warm-" rep))
  (def kids (filter |(not= ($ :run) run-id) (records (ctx :server) run-id true)))
  (def order @[])
  (def by @{})
  (each x kids
    (unless (by (x :run)) (array/push order (x :run)) (put by (x :run) @[]))
    (array/push (by (x :run)) x))
  (def spans (seq [k :in order :let [v (by k)]]
               [(min ;(map |($ :t_recv) v)) (max ;(map |($ :t_done) v))]))
  (def overlap (when (= 3 (length spans))
                 (max 0 (- (min ;(map last spans)) (max ;(map first spans))))))
  (unless (= 3 (length order))
    (array/push (row :problems) (string (length order) " children seen by the model, expected 3")))
  (each child order
    (def exp (tasks/sub-step-expect child))
    (unless (some |(string/find exp (let [r ($ :last_result)] (if (string? r) r ""))) (non-aux (by child)))
      (array/push (row :problems) (string child ": no " exp))))
  (merge-into row @{:scenario "subagents task" :ok (empty? (row :problems)) :children (length order)
                    :child_requests (length kids) :child_req_bytes (sum (map |($ :body_bytes) kids))
                    :child_first_bytes (when (not (empty? kids)) (min ;(map |($ :body_bytes) kids)))
                    :child_overlap_s overlap
                    :children_span_s (when (not (empty? spans))
                                       (- (max ;(map last spans)) (min ;(map first spans))))}))

(defn- p50 [rs k] (pct (col rs k) 0.5))

(defn- omp-summary [rows]
  (def lines @["| scenario | agent | n | ok | wall ms p50 | wall ms p90 | to 1st req ms p50 | tool gap ms p50 | exit after answer ms p50 | RSS MB p50 | tree RSS MB p50 | detached RSS MB p50 | CPU ms p50 | turns | req bytes p50 | 1st req bytes |"
               (string "|" (string/repeat "---|" 16))])
  (each [[scenario agent] rs] (groups-of rows |(not (string/has-prefix? "edit " ($ :scenario))))
    (array/push lines (row scenario agent (length rs) (count-true rs :ok)
                           (ms (p50 rs :wall_s)) (ms (pct (col rs :wall_s) 0.9)) (ms (p50 rs :startup_s))
                           (ms (p50 rs :tool_gap_s)) (ms (p50 rs :shutdown_s)) (mb (p50 rs :rss_kb)) (mb (p50 rs :tree_rss_kb))
                           (mb (p50 rs :detached_rss_kb)) (ms (p50 rs :cpu_s)) (num (p50 rs :turns))
                           (num (p50 rs :req_bytes)) (num (p50 rs :first_req_bytes)))))
  (string (string/join lines "\n") "\n"))

(defn- tokens-table [rows]
  (def lines @["| scenario | agent | 1st req bytes | system | tools | messages | tools offered | req bytes total p50 | ≈tokens total (bytes/4) |"
               "|---|---|---|---|---|---|---|---|---|"])
  (each [[scenario agent] rs] (groups-of rows |(and (string/has-prefix? "task " ($ :scenario)) ($ :first_req_bytes)))
    (def total (p50 rs :req_bytes))
    (array/push lines (row scenario agent (num (p50 rs :first_req_bytes)) (num (p50 rs :system_bytes))
                           (num (p50 rs :tools_bytes)) (num (p50 rs :messages_bytes))
                           (length (or ((rs 0) :tool_names) [])) (num total) (num (when total (/ total 4))))))
  (string (string/join lines "\n") "\n"))

(defn- extra-table [rows]
  (def lines @[])
  (def res (groups-of rows |(= ($ :scenario) "resume -c")))
  (unless (empty? res)
    (array/push lines "| resume -c | n | ok | wall ms p50 | to 1st req ms p50 | 1st req bytes | messages carried |"
                "|---|---|---|---|---|---|---|")
    (each [[_ agent] rs] res
      (array/push lines (row agent (length rs) (count-true rs :ok) (ms (p50 rs :wall_s)) (ms (p50 rs :startup_s))
                             (num (p50 rs :first_req_bytes)) (num (p50 rs :history_messages)))))
    (array/push lines ""))
  (def comp (groups-of rows |(string/has-prefix? "compact" ($ :scenario))))
  (unless (empty? comp)
    (array/push lines "| scenario | agent | n | ok | compacted | wall ms p50 | turns | summary requests | peak req bytes | 1st req after last summary | req bytes total |"
                "|---|---|---|---|---|---|---|---|---|---|---|")
    (each [[scen agent] rs] comp
      (array/push lines (row scen agent (length rs) (count-true rs :ok) (count-true rs :compacted) (ms (p50 rs :wall_s))
                             (num (p50 rs :turns)) (num (p50 rs :aux_requests)) (num (p50 rs :peak_req_bytes))
                             (num (p50 rs :after_compact_bytes)) (num (p50 rs :req_bytes)))))
    (array/push lines ""))
  (def sub (groups-of rows |(= ($ :scenario) "subagents task")))
  (unless (empty? sub)
    (array/push lines "| subagents | n | ok | wall ms p50 | children span ms p50 | children overlap ms p50 | child requests | child req bytes p50 | tree RSS MB p50 |"
                "|---|---|---|---|---|---|---|---|---|")
    (each [[_ agent] rs] sub
      (array/push lines (row agent (length rs) (count-true rs :ok) (ms (p50 rs :wall_s)) (ms (p50 rs :children_span_s))
                             (ms (p50 rs :child_overlap_s)) (num (p50 rs :child_requests)) (num (p50 rs :child_req_bytes))
                             (mb (p50 rs :tree_rss_kb)))))
    (array/push lines ""))
  (string/join lines "\n"))

(defn- edits-report
  "Accuracy per case and agent, and the tool-result texts that differ between agents."
  [rows]
  (def er (filter |(string/has-prefix? "edit " ($ :scenario)) rows))
  (if (empty? er) ""
    (do
      (def agent-names (distinct (map |($ :agent) er)))
      (def cases (distinct (map |[(last (string/split " " ($ :scenario))) ($ :case)] er)))
      (defn runs-of [a mode c] (filter |(and (= ($ :agent) a) (= ($ :case) c) (= ($ :scenario) (string "edit " mode))) er))
      (def out @[(string "| mode | case | " (string/join agent-names " | ") " | files identical across agents |")
                 (string "|---|---|" (string/repeat "---|" (+ 1 (length agent-names))))])
      (def totals @{})
      (each [mode c] cases
        (def finals @{})
        (def cells
          (seq [a :in agent-names]
            (def rs (runs-of a mode c))
            (def good (count-true rs :file_ok))
            (unless (totals [a mode]) (put totals [a mode] @[0 0]))
            (def t (totals [a mode]))
            (+= (t 0) good)
            (+= (t 1) (length rs))
            (each r rs (put finals (r :file_after) true))
            (string good "/" (length rs)
                    (cond (= good (length rs)) "" (all |($ :file_unchanged) rs) " (unchanged)" " (changed)"))))
        (array/push out (string "| " mode " | " c " | " (string/join cells " | ") " | "
                                (if (= 1 (length finals)) "yes" "NO") " |")))
      (array/push out (string "| **total** | | "
                              (string/join (seq [a :in agent-names]
                                             (def tr (or (totals [a "replace"]) [0 0]))
                                             (def th (or (totals [a "hashline"]) [0 0]))
                                             (string "replace " (tr 0) "/" (tr 1) ", hashline " (th 0) "/" (th 1)))
                                           " | ")
                              " | |"))
      (array/push out "" "Tool results per case (rep 0; `stable` = identical text in every rep):" "")
      (defn norm [s] (if (string? s) s ""))
      (each [mode c] cases
        (array/push out (string "#### " mode " / " c))
        (each what [:read_result :edit_result]
          (def texts @[])
          (each a agent-names
            (def rs (runs-of a mode c))
            (unless (empty? rs)
              (array/push texts [a (norm ((rs 0) what)) (= 1 (length (distinct (map |(norm ($ what)) rs))))])))
          (def same (= 1 (length (distinct (map |($ 1) texts)))))
          (array/push out (string "- " what ": " (if same "identical across agents" "DIFFERS")))
          (when (or (not same) (= what :edit_result))
            (each [a t stable] texts
              (def shown (if (<= (length t) 600) t (string (string/slice t 0 600) "... [" (length t) " chars]")))
              (array/push out (string "  - " a (if stable "" " (varies across reps)") ":"))
              (array/push out (string "    ```\n" (string/join (map |(string "    " $) (string/split "\n" shown)) "\n") "\n    ```")))))
        (array/push out ""))
      (string (string/join out "\n") "\n"))))

(defn- omp-suite [opts]
  (def only (string/split "," (opts :only)))
  (def case-names (when (not= (opts :cases) "") (string/split "," (opts :cases))))
  (def cases (filter |(or (nil? case-names) (index-of ($ 1) case-names)) tasks/edit-cases))
  (def specs
    (seq [spec :in (opts :agent)]
      (def i (string/find "=" spec))
      (def name (string/slice spec 0 i))
      (def binary (os/realpath (string/slice spec (+ i 1))))
      (def colon (last (string/find-all ":" name)))
      (def [lbl kind] (if colon [(string/slice name 0 colon) (string/slice name (+ colon 1))] [name name]))
      (unless (agents kind) (error (string "unknown agent kind " kind)))
      [lbl kind (if-let [p (get-in agents [kind :prepare])] (p binary (ctx :out)) binary)]))
  (def rows @[])
  (defer (stop-server (ctx :server))
    (each [lbl kind binary] specs
      (when (index-of "startup" only)
        (array/concat rows (startup lbl kind binary))
        (log-line (string lbl ": startup")))
      (when (index-of "oneshot" only) # hello, cold (fresh HOME) and warm
        (fresh-home (string (ctx :out) "/" lbl "/warm-home") kind)
        (for rep 0 (ctx :reps)
          (each mode ["cold" "warm"] (array/push rows ((task-run lbl kind binary "hello" rep mode) 0))))
        (log-line (string lbl ": oneshot")))
      (fresh-home (string (ctx :out) "/" lbl "/warm-home") kind)
      (task-run lbl kind binary "hello" "warmup" "warm")
      (when (index-of "tasks" only)
        (each t (string/split "," (opts :tasks))
          (unless (= t "hello")
            (for rep 0 (ctx :reps) (array/push rows ((task-run lbl kind binary t rep "warm") 0)))))
        (log-line (string lbl ": tasks")))
      (when (index-of "edits" only)
        (each c cases (for rep 0 (ctx :reps) (array/push rows (edit-case-run lbl kind binary c rep))))
        (log-line (string lbl ": edits")))
      (when (index-of "resume" only)
        (for rep 0 (ctx :reps) (array/push rows (resume-run lbl kind binary rep)))
        (log-line (string lbl ": resume")))
      (when (index-of "compact" only)
        (each t ["compact" "compact-async"] (for rep 0 (ctx :reps) (array/push rows (compact-run lbl kind binary rep t))))
        (log-line (string lbl ": compact")))
      (when (and (index-of "subagents" only) (not (get-in agents [kind :no-task-tool]))) # needs the task tool
        (for rep 0 (ctx :reps) (array/push rows (subagent-run lbl kind binary rep)))
        (log-line (string lbl ": subagents")))))
  (def out (ctx :out))
  (spit-json (string out "/results.json") rows)
  (def table (omp-summary rows))
  (def tokens (tokens-table rows))
  (def extra (extra-table rows))
  (def edits (edits-report rows))
  (spit (string out "/summary.md") (string table "\n" tokens "\n" extra))
  (spit (string out "/tokens.md") tokens)
  (spit (string out "/edits.md") edits)
  (print table "\n" tokens "\n" extra)
  (print (first (string/split "\n\nTool results" edits)))
  (def bad (filter |(not ($ :ok)) rows))
  (each r (array/slice bad 0 (min 30 (length bad)))
    (eprint "FAILED " (r :agent) " " (r :scenario) " " (or (r :case) "") " " (r :rep) " "
            (string/join (or (r :problems) [(string "exit " (r :exit))]) "; ")))
  (if (empty? bad) 0 1))

# ------------------------------------------------------------ Rust suite

(defn- rust-run [lbl kind binary task rep &opt steps-budget]
  (def run-id (string lbl "-" task "-" rep))
  (def tname (string "rust-" task))
  (def base (string (ctx :out) "/runs/" run-id))
  (def ws (fresh-dir base))
  (write-files ws tasks/rust-base-files)
  (def home (string base "/home"))
  (mkdirs (string home "/tmp"))
  (def env ((get-in agents [kind :setup]) home ((ctx :server) :port)))
  (def prompt-text (string "[bench:" tname ":" run-id "] Do the benchmark task in this workspace."))
  (def cmd [binary ;(fill (get-in agents [kind :prompt]) {:prompt prompt-text :session "bench" :ws ws :model model
                                                          :steps (or steps-budget 24)})])
  (def r (run-measured cmd ws env base))
  (def recs (non-aux (records (ctx :server) run-id)))
  (def problems (evaluate tname run-id recs ws (r :exit)))
  (when (and (not (empty? recs)) (not (index-of ((recs 0) :dialect) ["scheme" "janet"])))
    (array/push problems "unknown dialect"))
  (merge @{:agent lbl :task task :rep rep} r
         @{:turns (length recs) :req_bytes (sum (map |($ :body_bytes) recs))
           :prompt_tokens (sum (map |(get-in $ [:usage :prompt_tokens]) recs))
           :completion_tokens (sum (map |(get-in $ [:usage :completion_tokens]) recs))
           :first_req_bytes (when-let [f (first recs)] (f :body_bytes))
           :startup_s (when-let [f (first recs)] (- (f :t_recv) (r :t0)))
           :shutdown_s (when-let [l (last recs)] (- (r :t1) (l :t_done)))
           :tool_gaps_s (gaps-of recs) :ok (empty? problems) :problems problems :steps_budget steps-budget}))

(defn- budgets
  "The port's budget for a task, from the Rust runs of it: 1.5x Rust's median turns (at
  least Rust's + 2), 1.5x its median scripted prompt tokens and request bytes (at least 2000
  tokens / 8000 bytes), 1.5x its median wall time (at least Rust's + 0.5 s)."
  [runs]
  (def turns (median (col runs :turns)))
  (def wall (median (col runs :wall_s)))
  {:steps (max (math/ceil (* 1.5 turns)) (+ (math/floor turns) 2))
   :prompt_tokens (max (* 1.5 (median (col runs :prompt_tokens))) 2000)
   :req_bytes (max (* 1.5 (median (col runs :req_bytes))) 8000)
   :wall_s (max (* 1.5 wall) (+ wall 0.5))})

(defn- over-budget [r b]
  (seq [[k name] :in [[:turns "steps"] [:prompt_tokens "tokens"] [:req_bytes "bytes"] [:wall_s "wall"]]
        :when (> (r k) (b (if (= k :turns) :steps k)))]
    name))

(defn- concurrency [mode binary server n lbl steps]
  (def task (ctx :conc-task))
  (def base (string (ctx :out) "/conc/" lbl))
  (rmrf base)
  (mkdirs base)
  (def home (string base "/home"))
  (mkdirs (string home "/tmp"))
  (def kind (if (= mode "rust") "rust" "omp-native-run"))
  (def env ((get-in agents [kind :setup]) home (server :port)))
  (def sock (string home "/d.sock"))
  (def daemon
    (when (= mode "port-daemon")
      (def h (spawn-measured [binary ;(fill (get-in agents [kind :serve]) {:socket sock})] home env
                             (string base "/daemon") :time-bin (ctx :time-bin)))
      (for _ 0 200 (when (os/stat sock) (break)) (ev/sleep 0.02))
      h))
  (def t0 (now))
  (def runs
    (seq [i :range [0 n]]
      (def run-id (string "conc-" (string/replace-all " " "_" lbl) "-" i))
      (def ws (string base "/ws" i))
      (write-files ws tasks/rust-base-files)
      (def prompt-text (string "[bench:rust-" task ":" run-id "] Do the benchmark task in this workspace."))
      (def template (get-in agents [kind (if (= mode "port-daemon") :ask :prompt)]))
      (def cmd [binary ;(fill template {:prompt prompt-text :session (string "c" i) :ws ws :model model :steps steps :socket sock})])
      [run-id ws (spawn-measured cmd ws env (string base "/run" i) :time-bin (ctx :time-bin))]))
  (def results (seq [[_ _ h] :in runs] (wait-measured h (ctx :timeout))))
  (def wall (- (now) t0))
  (def daemon-stats
    (when daemon
      # Stop the daemon itself (time's child, when under time), so time still reports on it.
      (def kids (tree-pids (daemon :pid)))
      (kill-pids (if (ctx :time-bin) (filter |(not= $ (daemon :pid)) kids) kids) "TERM")
      (wait-measured daemon 10)))
  (var ok 0)
  (def problems @[])
  (eachp [i [run-id ws _]] runs
    (def pr (evaluate (string "rust-" task) run-id (non-aux (records server run-id)) ws ((results i) :exit)))
    (when (empty? pr) (++ ok))
    (array/concat problems (map |(string "session " i ": " $) pr)))
  # Overlap: the largest number of this scenario's model requests in flight at once.
  (def events (sorted (array/concat @[] ;(seq [[run-id] :in runs r :in (records server run-id)]
                                           [[(r :t_recv) 1] [(r :t_done) -1]]))))
  (var cur 0)
  (var peak 0)
  (each [_ d] events (+= cur d) (set peak (max peak cur)))
  (def rss (map |(or ($ :rss_kb) 0) results))
  @{:agent lbl :sessions n :wall_s wall :ok ok :problems (array/slice problems 0 (min 10 (length problems)))
    :sum_rss_kb (+ (sum rss) (or (and daemon-stats (daemon-stats :rss_kb)) 0))
    :max_client_rss_kb (max 0 ;rss)
    :daemon_rss_kb (and daemon-stats (daemon-stats :rss_kb))
    :cpu_s (+ (sum (map |(or ($ :cpu_s) 0) results)) (or (and daemon-stats (daemon-stats :cpu_s)) 0))
    :peak_in_flight peak})

(defn- rust-summary [runs budget-of conc opts]
  (def agent-names (distinct (map |($ :agent) runs)))
  (def lines @["# Benchmark run" ""
               (string "reps per task: " (opts :reps) "; concurrency: " (opts :concurrency) " sessions of `"
                       (opts :conc-task) "` with " (opts :conc-latency-ms) " ms simulated model latency") ""
               "## Per task (median / p90 over reps)" ""
               "| task | agent | ok | wall s | startup s | turns | req KB | prompt tok | tool gap ms med/p90 | RSS MB | CPU s | budget |"
               "|---|---|---|---|---|---|---|---|---|---|---|---|"])
  (def verdicts @{})
  (each t tasks/rust-task-order
    (each a agent-names
      (def rs (filter |(and (= ($ :task) t) (= ($ :agent) a)) runs))
      (unless (empty? rs)
        (def gaps (mapcat |($ :tool_gaps_s) rs))
        (var bud "-")
        (when (and (not= a "rust") (budget-of t))
          (def b (budget-of t))
          (def medrun (tabseq [k :in [:turns :prompt_tokens :req_bytes :wall_s]] k (median (col rs k))))
          (def over (over-budget medrun b))
          (def runs-over (length (filter |(not (empty? (over-budget $ b))) rs)))
          (def passed (and (empty? over) (all |($ :ok) rs)))
          (put verdicts (string t "/" a) passed)
          (set bud (string (if passed "PASS" (string "FAIL " (string/join (if (empty? over) ["incorrect"] over) ",")))
                           " (" runs-over "/" (length rs) " runs over)")))
        (when (and (not= a "rust") (nil? (budget-of t)))
          (def passed (all |($ :ok) rs))
          (put verdicts (string t "/" a) passed)
          (set bud (if passed "correct (no budget)" "FAIL incorrect")))
        (array/push lines
                    (row t a (string (count-true rs :ok) "/" (length rs))
                         (string (fmt (median (col rs :wall_s)) 3) " / " (fmt (pct (col rs :wall_s) 0.9) 3))
                         (fmt (median (col rs :startup_s)) 3) (fmt (median (col rs :turns)))
                         (fmt (/ (median (col rs :req_bytes)) 1024) 1) (fmt (median (col rs :prompt_tokens)))
                         (if (empty? gaps) "-"
                           (string (fmt (* 1000 (median gaps)) 1) " / " (fmt (* 1000 (pct gaps 0.9)) 1)))
                         (fmt (when-let [x (median (col rs :rss_kb))] (/ x 1024)) 1)
                         (fmt (median (col rs :cpu_s)) 3) bud)))))
  (array/push lines "" "## Budgets derived from the Rust runs" "" "| task | steps | prompt tokens | request KB | wall s |"
              "|---|---|---|---|---|")
  (each t tasks/rust-task-order
    (when-let [b (budget-of t)]
      (array/push lines (row t (b :steps) (string/format "%.0f" (b :prompt_tokens))
                             (string/format "%.1f" (/ (b :req_bytes) 1024)) (string/format "%.3f" (b :wall_s))))))
  (unless (empty? conc)
    (array/push lines "" "## Concurrency" ""
                "| agent | sessions ok | wall s | peak in-flight model requests | total RSS MB | largest client RSS MB | daemon RSS MB | CPU s |"
                "|---|---|---|---|---|---|---|---|")
    (each c conc
      (array/push lines (row (c :agent) (string (c :ok) "/" (c :sessions)) (string/format "%.3f" (c :wall_s))
                             (c :peak_in_flight) (string/format "%.1f" (/ (c :sum_rss_kb) 1024))
                             (string/format "%.1f" (/ (c :max_client_rss_kb) 1024))
                             (fmt (when (c :daemon_rss_kb) (/ (c :daemon_rss_kb) 1024)) 1)
                             (string/format "%.2f" (c :cpu_s))))))
  (def probs (array/concat
               (seq [r :in runs :unless (empty? (r :problems))]
                 (string "- " (r :agent) " " (r :task) " #" (r :rep) ": " (string/join (r :problems) "; ")))
               (seq [c :in conc p :in (c :problems)] (string "- concurrency " (c :agent) ": " p))))
  (unless (empty? probs)
    (array/push lines "" "## Problems" "" ;(array/slice probs 0 (min 60 (length probs)))))
  [(string (string/join lines "\n") "\n") verdicts])

(defn- rust-suite [opts]
  (def ports (seq [p :in (opts :port)]
               (def i (string/find "=" p))
               [(string/slice p 0 i) (os/realpath (string/slice p (+ i 1)))]))
  (def rust (when (opts :rust) (os/realpath (opts :rust))))
  (def runs @[])
  (def budget-of @{})
  (def conc @[])
  (defer (stop-server (ctx :server))
    (each t (string/split "," (opts :tasks))
      (when rust
        (def rust-runs (seq [rep :range [0 (ctx :reps)]]
                         (def r (rust-run "rust" "rust" rust t rep))
                         (log-line (string/format "rust %s #%d: %.3fs ok=%j %j" t rep (r :wall_s) (r :ok) (r :problems)))
                         r))
        (array/concat runs rust-runs)
        (put budget-of t (budgets rust-runs)))
      (each [lbl binary] ports
        (for rep 0 (ctx :reps)
          (def b (budget-of t))
          (def r (rust-run lbl "omp-native-run" binary t rep (when b (b :steps))))
          (put r :over_budget (if b (over-budget r b) @[]))
          (array/push runs r)
          (log-line (string/format "%s %s #%d: %.3fs ok=%j over=%j %j" lbl t rep (r :wall_s) (r :ok) (r :over_budget) (r :problems))))))
    (when (> (opts :concurrency) 0)
      (def slow (start-server (ctx :out) script (opts :conc-latency-ms) "server-slow"))
      (defer (stop-server slow)
        (def steps (get-in budget-of [(opts :conc-task) :steps] 24))
        (when rust
          (array/push conc (concurrency "rust" rust slow (opts :concurrency) "rust (N processes)" steps)))
        (each [lbl binary] ports
          (array/push conc (concurrency "port-run" binary slow (opts :concurrency) (string lbl " (N processes)") steps))
          (array/push conc (concurrency "port-daemon" binary slow (opts :concurrency) (string lbl " (daemon)") steps)))
        (each c conc (log-line (string/format "concurrency %s: %.3fs ok=%d/%d" (c :agent) (c :wall_s) (c :ok) (c :sessions)))))))
  (def [summary verdicts] (rust-summary runs budget-of conc opts))
  (spit-json (string (ctx :out) "/results.json") {:runs runs :budgets budget-of :concurrency conc :verdicts verdicts})
  (spit (string (ctx :out) "/summary.md") summary)
  (print summary)
  (if (and (all |(= (get $ :ok) (get $ :sessions)) conc) (all identity (values verdicts))) 0 1))

# ------------------------------------------------------------ command line

(def- defaults
  {"omp" @{:reps 10 :out "/tmp/omp-bench" :timeout 120 :only "startup,oneshot,tasks,edits,resume,compact,subagents"
           :tasks (string/join tasks/omp-task-order ",") :cases "" :net "isolated" :agent @[]}
   "rust" @{:reps 5 :out "/tmp/bench-run" :timeout 300 :tasks (string/join tasks/rust-task-order ",")
            :concurrency 8 :conc-task "multi" :conc-latency-ms 100 :net "isolated" :port @[]}})

(defn- usage [msg]
  (eprint msg)
  (eprint "usage: janet bench.janet omp --agent [LABEL:]KIND=BINARY ... | rust [--rust BIN] --port LABEL=BIN ... | --serve PORT LOG [MS]")
  (os/exit 2))

(defn- parse-args [suite argv]
  (def opts (table/clone (or (defaults suite) (usage (string "unknown suite " suite)))))
  (var i 0)
  (while (< i (length argv))
    (def a (argv i))
    (unless (and (string/has-prefix? "--" a) (< (+ i 1) (length argv))) (usage (string "bad argument " a)))
    (def k (keyword (string/slice a 2)))
    (def v (argv (+ i 1)))
    (def cur (get opts k :missing))
    (cond
      (array? cur) (array/push cur v)
      (number? cur) (put opts k (or (scan-number v) (usage (string a " expects a number"))))
      (or (string? cur) (index-of k [:rust :time])) (put opts k v)
      (usage (string "unknown option " a)))
    (+= i 2))
  opts)

(defn main [_ & argv]
  (when (= (first argv) "--serve")
    (serve (scan-number (argv 1)) (argv 2) (scan-number (get argv 3 "0")))
    (os/exit 0))
  (def suite (first argv))
  (def opts (parse-args suite (array/slice argv 1)))
  (when (and (= suite "omp") (empty? (opts :agent))) (usage "omp: at least one --agent"))
  (when (and (= suite "rust") (empty? (opts :port))) (usage "rust: at least one --port"))
  (when (= (opts :net) "isolated") (isolate-network script argv))
  (def out (do (mkdirs (opts :out)) (os/realpath (opts :out))))
  (init-page-size)
  (def time-bin (unless (= (opts :time) "none") (find-gnu-time (opts :time))))
  (log-line (if time-bin (string "peak RSS and CPU from " time-bin) "peak RSS and CPU sampled from /proc (no time program)"))
  (set ctx @{:out out :reps (opts :reps) :timeout (opts :timeout) :time-bin time-bin :conc-task (opts :conc-task)
             :server (start-server out script)})
  (os/exit (if (= suite "omp") (omp-suite opts) (rust-suite opts))))
