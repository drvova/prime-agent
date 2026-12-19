# The cross-turn tool-call loop guard (oh-my-pi, MIT: packages/ai/src/utils/tool-call-loop-guard.ts,
# coding-agent session/settings-tool-call-loop-guard.ts, stream-guards.ts LoopGuards,
# tool-call-loop-redirect.ts and prompts/system/(unresolved-)tool-call-loop-redirect.md):
# a turn has no request cap, so a model repeating one tool call is steered instead. Each
# finished assistant turn is recorded; a call pattern repeated for `threshold` consecutive
# turns (by exact arguments, or by arguments with prose digits erased while the assistant's
# own text repeats too), or `threshold` consecutive turns that called only tools that do not
# exist, earns a <system-interrupt> corrective before the next request.
#
# Settings (model.toolCallLoopGuard.*): enabled (true), threshold (5), exemptTools (OMP's
# ["wait" "vibe_wait"]): a turn of only exempt calls may have changed state, so it ends the
# repetition, unless every result was flagged useless (agent/loop.janet run-tool; omp's
# wait when it delivered nothing) and nothing else joined the context: that idle poll is
# skipped, so alternating it with a repeated call cannot hide the loop. OMP's `noop` flag
# (an exempt poll counted as an ordinary call) has no omp tool that sets it; tools run as
# bash commands (OMP's exemptionAlias) do not exist here.
#
# (loop-guard-hook agent settings) is a :model-request hook (agent/loop.janet): before a
# request it records the newest assistant entry not yet recorded, with its tool results, and
# on a detection answers {:inject [corrective]}, OMP's redirect pushed after the turn. A turn
# recorded only once the next user turn began (it ended without another request: cancelled,
# out of steps or time) still counts, but its corrective is dropped: it belonged to that turn
# (OMP records at turn end and skips an aborted one), and the new prompt has moved on.

(def loop-guard-settings
  (settings-section :loop-guard "model.toolCallLoopGuard"
    [["model.toolCallLoopGuard.enabled" :boolean true "Detect repeated tool-call patterns across turns and inject a corrective steer"]
     ["model.toolCallLoopGuard.threshold" :number 5 "Consecutive repeated tool-call patterns required before the corrective steer is injected"]
     ["model.toolCallLoopGuard.exemptTools" :array ["wait" "vibe_wait"]
      "Tool names that may repeat consecutively without triggering the cross-turn loop guard"]]))

(def- result-summary-limit 200)
(def- arguments-summary-limit 400)
(def- intent-fields ["i" "__intent"])
(def- path-key-words
  {"path" true "paths" true "file" true "files" true "filepath" true "filepaths" true "filename" true
   "filenames" true "dir" true "dirs" true "directory" true "directories" true "cwd" true "url" true
   "urls" true "uri" true "uris" true})
# Keys whose changing value advances through a result set instead of repeating it.
(def- progress-key-words
  {"skip" true "offset" true "limit" true "page" true "pagenum" true "pageindex" true "pagesize" true
   "cursor" true "since" true "before" true "after" true "start" true "from" true "first" true "take" true})

# canonicalizeToolCallValue: the intent fields dropped (json-encode sorts keys).
(defn- canonical [value]
  (cond
    (indexed? value) (map canonical value)
    (dictionary? value) (tabseq [[k v] :pairs value :unless (index-of (string k) intent-fields)] (string k) (canonical v))
    value))

# PATH_ARGUMENT_KEY / PROGRESS_ARGUMENT_KEY: a word of the key (camelCase split, then _ or -).
(def- camel-peg (peg/compile ~(* (<- (+ (range "az") (range "09"))) (> 0 (range "AZ")))))
(defn- verbatim-key? [key]
  (def snake (peg/replace-all camel-peg (fn [m & _] (string m "_")) key))
  (some |(let [w (string/ascii-lower $)] (or (path-key-words w) (progress-key-words w)))
        (mapcat |(string/split "-" $) (string/split "_" snake))))

# A whitespace-delimited token that names a distinct filesystem target keeps its digits.
(def- extension-peg (peg/compile ~(* (between 1 8 (+ :w (set "_-"))) -1)))
(defn- path-like? [token]
  (or (string/find "/" token) (string/find "\\" token)
      (when-let [dot (last (string/find-all "." token))]
        (peg/match extension-peg token (+ dot 1)))))

(def- digit-run-peg (peg/compile '(some :d)))
(def- digits-peg
  (peg/compile ~(% (any (+ (<- (some :s))
                           (/ (<- (some :S)) ,|(if (path-like? $) $ (peg/replace-all digit-run-peg "<n>" $))))))))

# normalizeToolCallValue: prose digits erased and numbers typed only, except under keys that
# name paths or advance through results.
(defn- normalized [value &opt key]
  (def verbatim (and key (verbatim-key? key)))
  (cond
    (indexed? value) (map |(normalized $ key) value)
    (string? value) ["string" (if verbatim value (first (peg/match digits-peg value)))]
    (number? value) (if verbatim value ["number"])
    (dictionary? value) (tabseq [[k v] :pairs value :unless (index-of (string k) intent-fields)] (string k) (normalized v (string k)))
    value))

# Whitespace runs collapsed to one space, trimmed.
(def- words-peg (peg/compile ~(any (+ (some :s) (<- (some :S))))))
(defn- squash [text] (string/join (peg/match words-peg text) " "))

(defn- summarize [text limit]
  (def text (squash text))
  (if (<= (length text) limit)
    text
    (do
      (var end limit)
      (while (and (> end 0) (= 0x80 (band (text end) 0xc0))) (-- end))
      (string (string/slice text 0 end) "…"))))

(defn- calls-of [message] (filter |(= :tool-call ($ :type)) (message :content)))

(defn- fingerprint [calls value-of]
  (json-encode (sort (map |(json-encode [($ :name) (value-of ($ :arguments))]) calls))))

(defn new-loop-guard
  "OMP ToolCallLoopGuard: threshold (at least 1) and the exempt tool names."
  [threshold exempt-tools]
  @{:threshold (max 1 (math/trunc threshold)) :exempt (tabseq [t :in exempt-tools] t true) :count 0 :unresolved 0})

(defn- reset [guard]
  (each k [:hash :normalized :text] (put guard k nil))
  (put guard :count 0)
  (put guard :unresolved 0))

(defn- detection [kind call count turn]
  (def result (find |(= (call :id) ($ :id)) (turn :results)))
  {:kind kind :tool-name (call :name) :count count
   :result-summary (summarize (string/join (seq [b :in (get result :content []) :when (= :text (b :type))] (b :text)) "\n")
                              result-summary-limit)
   :arguments-summary (summarize (json-encode (canonical (call :arguments))) arguments-summary-limit)})

(defn loop-guard-record
  "OMP ToolCallLoopGuard.recordTurn: records turn {:message assistant :results [tool-result]
  :unresolved {call-id true} :injected bool} (:injected: other context joined after it) and
  returns the repetition it completes, {:kind
  :repeated-tool-call|:unresolved-tool-call :tool-name :count :result-summary
  :arguments-summary}, or nil."
  [guard turn]
  (def calls (calls-of (turn :message)))
  (cond
    (empty? calls) (do (reset guard) (break nil))
    # Nothing ran, so varying the missing name or its arguments is still no progress.
    (all |(get-in turn [:unresolved ($ :id)]) calls) (put guard :unresolved (+ 1 (guard :unresolved)))
    (all |(get-in guard [:exempt ($ :name)]) calls)
    (do (unless (and (not (turn :injected))
                     (all (fn [c] (get (find |(= (c :id) ($ :id)) (turn :results)) :useless)) calls))
          (reset guard))
      (break nil))
    (put guard :unresolved 0))
  (def hash (fingerprint calls canonical))
  (def normal (fingerprint calls normalized))
  (def text (squash (string/join (seq [b :in (get-in turn [:message :content]) :when (= :text (b :type))] (b :text)) " ")))
  # The digit-erased fingerprint continues the run only when the assistant's text repeats
  # too, which keeps narration-varying iteration out of the detector.
  (def repeat (or (= hash (guard :hash))
                  (and (not (empty? text)) (= normal (guard :normalized)) (= text (guard :text)))))
  (put guard :count (if repeat (+ 1 (guard :count)) 1))
  (put guard :hash hash)
  (put guard :normalized (unless (empty? text) normal))
  (put guard :text (unless (empty? text) text))
  # The unresolved streak wins a tie: "that tool does not exist" is the corrective it needs.
  (cond
    (>= (guard :unresolved) (guard :threshold)) (detection :unresolved-tool-call (last calls) (guard :unresolved) turn)
    (>= (guard :count) (guard :threshold))
    (detection :repeated-tool-call (or (find |(not (get-in guard [:exempt ($ :name)])) calls) (first calls)) (guard :count) turn)))

(defn loop-guard-redirect
  "OMP renderToolCallLoopRedirect: the corrective for a detection."
  [d]
  (def result (if (empty? (d :result-summary)) "(no text result)" (d :result-summary)))
  (if (= :unresolved-tool-call (d :kind))
    (string "<system-interrupt reason=\"tool_call_loop_detected\">\n"
            "Your last " (d :count) " turns called only tools that do not exist. Latest: `" (d :tool-name) "` with\n"
            "`" (d :arguments-summary) "`\n\n"
            "Last result (truncated): `" result "`\n\n"
            "NEVER call a tool name that is not in your tool definitions. Call one of your defined tools by its exact name, or summarize findings and yield if complete.\n"
            "</system-interrupt>")
    (string "<system-interrupt reason=\"tool_call_loop_detected\">\n"
            "The `" (d :tool-name) "` call pattern repeated for " (d :count) " consecutive turns:\n"
            "`" (d :arguments-summary) "`\n\n"
            "Last result (truncated): `" result "`\n\n"
            "NEVER repeat the `" (d :tool-name) "` call pattern this turn. Change the operation or choose a different tool. Summarize findings and yield if complete.\n"
            "</system-interrupt>")))

(defn loop-guard-hook
  "The agent's loop guard per settings (agent/config.janet load-settings), a :model-request
  hook; nil when model.toolCallLoopGuard.enabled is false. Entries the context held when it
  was made (a reopened session's) are not recorded."
  [agent settings]
  (def s (settings-read loop-guard-settings settings))
  (when (s :enabled)
    (def guard (new-loop-guard (s :threshold) (filter |(and (string? $) (not (empty? $))) (s :exempt-tools))))
    (var seen (length (get-in agent [:context :history])))
    (fn [next request on-event]
      (def history (get-in agent [:context :history]))
      (def newest (find-index |(= :assistant (get-in $ [:message :role])) (reverse (array/slice history seen))))
      (def at (when newest (- (length history) 1 newest)))
      (set seen (length history))
      (def found
        (when at
          (def message (get-in history [at :message]))
          (def after (map |($ :message) (array/slice history (+ at 1))))
          (def tools (agent-tools agent))
          (def detection
            (loop-guard-record guard {:message message
                                      :results (filter |(= :tool-result ($ :role)) after)
                                      :injected (truthy? (find |(not= :tool-result ($ :role)) after))
                                      :unresolved (tabseq [c :in (calls-of message) :unless (get tools (c :name))] (c :id) true)}))
          (when (>= at (get agent :prompt-entry -1)) detection)))
      (if found
        {:inject [{:message {:role :user :content [{:type :text :text (loop-guard-redirect found)}]}}]
         :content @[] :usage (usage)}
        (next request on-event)))))
