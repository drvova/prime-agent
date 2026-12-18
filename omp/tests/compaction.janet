# Context compaction (agent/compaction.janet) with scripted model calls: threshold math, cut
# points, the summary request, the OMP `compaction` entry as OMP reads it back, overflow
# recovery, the threshold hook, manual compaction with instructions, split turns, JDN logs.
(def dir (string (or (os/getenv "TMPDIR") "/tmp") "/omp-compaction-" (os/time) "-"
                 (math/floor (* 1e9 (math/random)))))
(defn remove-tree [p]
  (when (= :directory (os/lstat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/lstat p) (os/rm p)))
(defn has? [text part] (truthy? (string/find part text)))
(defn text-message [text] {:role :user :content [{:type :text :text text}]})
(defn first-text [m] (get-in m [:content 0 :text]))
(defn pad [tag] (string tag " " (string/repeat "lorem ipsum " 50)))

# --- threshold math (compaction.ts resolveThresholdTokens) ----------------------------

(def defaults compaction-defaults)
(assert (= 30000 (effective-reserve-tokens 200000 defaults)))
(assert (= 170000 (compaction-threshold 200000 defaults)) "window less 15% reserve")
(assert (= 690000 (compaction-threshold 1000000 defaults)) "the default threshold is capped")
(assert (= 850000 (compaction-threshold 1000000 {:threshold-percent 85})) "a configured percentage is not capped")
(assert (= 170000 (compaction-threshold 200000 {:reserve-tokens 16384})) "15% beats a smaller explicit reserve")
(assert (= 160000 (compaction-threshold 200000 {:reserve-tokens 40000})))
(assert (= 13600 (compaction-threshold 16000 defaults)) "a defaulted impossible reserve gives way to 15%")
(assert (= 13600 (compaction-threshold 16000 {:reserve-tokens 16384})) "a reserve past the window too")
(assert (= 6000 (compaction-threshold 16000 {:reserve-tokens 10000})) "an explicit possible reserve is honoured")
(assert (= 100000 (compaction-threshold 200000 {:threshold-percent 50})))
(assert (= 1980 (compaction-threshold 2000 {:threshold-percent 150})) "percentages clamp to 99")
(assert (= 50000 (compaction-threshold 200000 {:threshold-tokens 50000 :threshold-percent 50})) "tokens win")
(assert (= 170000 (compaction-threshold 200000 {:threshold-tokens 300000})) "a trigger past the window")
(assert (should-compact? 170001 200000 {}))
(assert (not (should-compact? 170000 200000 {})))
(assert (not (should-compact? 999999 200000 {:enabled false})))
(assert (not (should-compact? 999999 nil {})))
(def from-settings (compaction-settings @{:merged @{"compaction" @{"thresholdPercent" 80 "keepRecentTokens" 1000
                                                                   "enabled" false}}}))
(assert (= 80 (from-settings :threshold-percent)))
(assert (= 1000 (from-settings :keep-recent-tokens)))
(assert (= false (from-settings :enabled)))
(assert (= 20000 ((compaction-settings @{}) :keep-recent-tokens)))
(assert (= 18 (usage-context-tokens (usage :input 10 :output 2 :cache-read 5 :cache-write 1))))

# Context tokens: the newest usable assistant usage, plus later messages, floored by the
# estimate of the whole projection; errored turns are no anchor.
(def counted (new-context))
(record-entry counted (text-message "hi"))
(record-entry counted {:role :assistant :content [{:type :text :text "a"}]} {:usage (usage :input 900 :output 100) :stop :stop})
(record-entry counted {:role :assistant :content [{:type :text :text "b"}]} {:usage (usage :input 5 :output 1) :stop :error})
(record-entry counted (text-message (string/repeat "x" 400)))
(def tokens (context-tokens counted))
(assert (= 1000 (tokens :anchor)))
(assert (= (+ 1000 (estimate-tokens [(get-in counted [:history 2 :message])]) (estimate-tokens [(get-in counted [:history 3 :message])]))
           (tokens :tokens)))
(assert (= (estimate-tokens (visible-messages (new-context))) 0))

# --- cut points (findCutPoint) ----------------------------------------------------------

(defn entry [id role] {:id id :message (if (= role :tool-result)
                                         {:role :tool-result :id "c" :name "read" :content [{:type :text :text "r"}]}
                                         {:role role :content [{:type :text :text "m"}]})})
(def cut-entries (map entry (range 8) [:user :assistant :tool-result :tool-result :assistant :user :assistant :tool-result]))
(def ten (fn [_] 10))
(assert (deep= {:first-kept 6 :turn-start 5 :split true} (find-cut-point cut-entries 25 ten)) "mid-turn: split")
(assert (deep= {:first-kept 5 :turn-start -1 :split false} (find-cut-point cut-entries 35 ten)) "at a user message")
(assert (deep= {:first-kept 4 :turn-start 0 :split true} (find-cut-point cut-entries 45 ten)))
(assert (deep= {:first-kept 6 :turn-start 5 :split true} (find-cut-point cut-entries 5 ten)) "the newest group stays")
(each keep (range 0 100 5)
  (assert (not= :tool-result (get-in cut-entries [((find-cut-point cut-entries keep ten) :first-kept) :message :role]))
          "never at a tool result"))
(assert (deep= {:first-kept 0 :turn-start -1 :split false} (find-cut-point cut-entries 1000 ten)) "everything fits")
(assert (deep= {:first-kept 0 :turn-start -1 :split false}
               (find-cut-point (map entry [0 1] [:tool-result :tool-result]) 1 ten)))

# --- overflow evidence (flags.ts) --------------------------------------------------------

(each text ["prompt is too long: 213462 tokens > 200000 maximum" "This model's maximum context length is 8192 tokens"
            "Input is too long for requested model." "Your input exceeds the context window of this model"
            "The input token count (1196265) exceeds the maximum number of tokens allowed (1048575)"
            "prompt (9000 tokens) + max tokens (4096) exceeds the context (8192)"
            "requested tokens (9000) exceed context window of 8192" "context length exceeded"
            "context_length_exceeded" "Error: 413 status code (no body)" "the request exceeds the limit of 200000 tokens"
            "request_too_large: too many total tokens" "chat history exceeds the 1000-message limit"
            "prompt filled the context window" "trying to keep 9000 tokens greater than the context length"]
  (assert (overflow-text? text 400) text))
(each text ["rate limit exceeded" "invalid api key" "model not found" "payload too large"]
  (assert (not (overflow-text? text 400)) text))
(assert (not (overflow-text? "429 Too many tokens, please wait" 429)) "a rate cap is not an overflow")
(assert (overflow-text? "upstream: read body failed" 400))
(assert (= :context-overflow ((classify-error 400 `{"error":{"message":"prompt is too long"}}`) :kind)))
(assert (= :rate-limit ((classify-error 429 `{"error":{"message":"too many tokens"}}`) :kind)))
(assert (= :context-overflow ((classify-error 413 "") :kind)))
(assert (= :payload-too-large ((classify-error 413 `{"error":{"message":"request entity too large"}}`) :kind)))
(assert (context-overflow? {:stop :error :error-message "prompt is too long" :content []}))
(assert (context-overflow? {:stop :stop :content [] :usage (usage :input 300 :cache-read 1)} 300) "usage past the window")
(assert (not (context-overflow? {:stop :error :error-message "boom" :content []} 300)))

# --- file lists and escaping ----------------------------------------------------------

(assert (= "# /abs/\nc.txt (Write)\n# src/\na.janet (Read)\nb.janet (Write)"
           (grouped-paths ["/abs/c.txt" "src/a.janet" "src/b.janet"]
                          |(string " (" ({"/abs/c.txt" "Write" "src/a.janet" "Read" "src/b.janet" "Write"} $) ")"))))
(assert (= "x.md\n# a/b/\nc.md\n## d/\ne.md" (grouped-paths ["x.md" "a/b/c.md" "a/b/d/e.md"])) "chains fold")
(assert (= "S\n\n<files>\nf (RW)\n</files>" (upsert-file-operations "S\n\n<files>\nold (Read)\n</files>\n" [] ["f"] @{"f" true})))
(assert (= "S" (upsert-file-operations "S" [] [])))
(assert (string/find "[…1 files elided…]" (upsert-file-operations "" (map |(string "f" $) (range 10 31)) [])))
(assert (= "&lt;/conversation> and &lt;Previous-Summary >" (escape-summary-tags "</conversation> and <Previous-Summary >")))

# --- a scripted model ------------------------------------------------------------------

# Summary requests (system = compaction-system-prompt) are answered by kind; turn requests
# from the queue of replies (a function of the request, or a reply).
(defn new-model []
  (def model @{:summary @[] :main @[] :replies @[]})
  (put model :call
       (fn [request on-event]
         (if (= compaction-system-prompt (request :system))
           (let [text (first-text (get-in request [:messages 0]))]
             (array/push (model :summary) request)
             {:role :assistant :stop :stop :usage (usage :input 1 :output 1)
              :content [{:type :text
                         :text (cond (has? text "pull request description") "I did things."
                                     (has? text "Turn prefix too large") "PREFIX SUMMARY"
                                     (has? text "Update existing handoff summary") (string "UPDATED SUMMARY " (length (model :summary)))
                                     (string "FIRST SUMMARY " (length (model :summary))))}]})
           (do
             (array/push (model :main) request)
             (when (empty? (model :replies)) (error "no scripted reply left"))
             (def reply (first (model :replies)))
             (array/remove (model :replies) 0)
             (if (function? reply) (reply request) reply)))))
  model)
(defn reply [stop u & content] {:role :assistant :content content :stop stop :usage u})
(defn tool-call [id name args] {:type :tool-call :id id :name name :arguments args})
(def tools @{})
(each name ["read" "edit" "write"]
  (define-tool tools {:name name :description name :params [[:path :string true]] :run (fn [args] (string name " ok"))}))
(defn new-agent [ctx model &opt extra]
  (merge @{:context ctx :call (model :call) :model "m" :tools tools :budget 6 :nested true} (or extra {})))
(defn script [model & replies] (array/concat (model :replies) replies))
(def small (usage :input 10 :output 2))

(defer (remove-tree dir)
  (os/mkdir dir)
  (def home (string dir "/home"))
  (os/mkdir home)
  (def dirs (omp-dirs :env {"HOME" home "TMPDIR" "/nonexistent-tmp"} :cwd (string home "/project")))

  # --- soft compaction of an OMP session, written as OMP's entry and read back --------
  (def model (new-model))
  (def ctx (open-omp-context nil :dirs dirs :model {:provider "openai" :api :openai-chat}))
  (def agent (new-agent ctx model))
  (script model (reply :tool-use small (tool-call "c1" "read" {:path "src/a.janet:1-10"}))
          (reply :stop small {:type :text :text (pad "read it")}))
  (agent-turn agent (pad "turn one"))
  (script model (reply :tool-use small (tool-call "c2" "edit" {:path "src/b.janet"}) (tool-call "c3" "write" {:path "/abs/c.txt"}))
          (reply :stop small {:type :text :text (pad "edited")}))
  (agent-turn agent "turn two")
  (script model (reply :stop small {:type :text :text (pad "answer three")}))
  (agent-turn agent "turn three")
  (def settings {:keep-recent-tokens 200})
  (def prep (prepare-compaction ctx settings))
  (assert (= 9 (prep :first-kept)) "the kept tail starts at the last user message")
  (assert (not (prep :split)))
  (assert (= 12 (prep :tokens-before)) "the newest usage")
  (def result (compact-context agent :settings settings))
  (assert (= 2 (length (model :summary))) "the history summary, then the short summary")
  (def request (first (model :summary)))
  (assert (= 13107 (request :max-tokens)) "min(0.8 x reserve, 16384)")
  (assert (= "m" (request :model)))
  (def prompt-text (first-text (get-in request [:messages 0])))
  (assert (string/has-prefix? "<conversation>\n[User]: turn one" prompt-text))
  (assert (has? prompt-text "\n\n[Tool Call]: read(path=\"src/a.janet:1-10\")\n\n[Tool Result]: read ok\n\n[Assistant]: read it"))
  (assert (has? prompt-text "[Tool Call]: edit(path=\"src/b.janet\"); write(path=\"/abs/c.txt\")"))
  (assert (has? prompt-text "\n</conversation>\n\nYou MUST summarize the conversation above"))
  (assert (not (has? prompt-text "<previous-summary>")))
  (assert (not (has? prompt-text "turn three")) "the kept tail is not summarized")
  (def files "<files>\n# /abs/\nc.txt (Write)\n# src/\na.janet (Read)\nb.janet (Write)\n</files>")
  (assert (= (string "FIRST SUMMARY 1\n\n" files) (result :summary)))
  (assert (= "I did things." (result :short-summary)))
  (assert (deep= {:readFiles @["src/a.janet"] :modifiedFiles @["/abs/c.txt" "src/b.janet"]} (result :details)))
  (def visible (visible-messages ctx))
  (assert (= 3 (length visible)))
  (assert (= (string "Prior model work/tool state available.\nMUST build on prior work; NEVER duplicate prior work.\n\n<summary>\n"
                     (result :summary) "\n</summary>")
             (first-text (first visible))))
  (assert (= "turn three" (first-text (visible 1))))
  (assert (< (result :tokens-after) (estimate-tokens (map |($ :message) (ctx :history)))))
  (assert (= 11 (length (ctx :history))) "the history itself is kept (exact recall)")

  # The entry as OMP writes it.
  (def path (omp-context-path ctx))
  (def lines (filter |(not (empty? $)) (string/split "\n" (slurp path))))
  (def line (last lines))
  (def keys-at (map |(string/find (string "\"" $ "\":") line)
                    ["type" "id" "parentId" "timestamp" "summary" "shortSummary" "firstKeptEntryId" "tokensBefore"
                     "tokensAfter" "method" "details"]))
  (assert (all number? keys-at) line)
  (assert (deep= keys-at (sorted keys-at)) "fields in OMP's order")
  (def written (json-decode line))
  (assert (= "compaction" (written :type)))
  (assert (= "soft" (written :method)))
  (assert (= 12 (written :tokensBefore)))
  (assert (= (result :tokens-after) (written :tokensAfter)))
  (def session (omp-read-session path))
  (def kept (get-in session [:by-id (written :firstKeptEntryId)]))
  (assert (= "turn three" (get-in kept [:message :content])) "firstKeptEntryId names the kept user message")
  (def rebuilt (omp-session-context session))
  (assert (deep= @["summary" "turn three" "answer"]
                 (map |(let [t (first-text ($ :message))]
                         (cond (has? t "FIRST SUMMARY 1") "summary" (string/has-prefix? "answer" t) "answer" t))
                      (rebuilt :entries))))
  (assert (empty? (rebuilt :gaps)) (string/format "%j" (rebuilt :gaps)))
  (def reopened (open-omp-context path :dirs dirs :model {:provider "openai" :api :openai-chat}))
  (assert (= (json-encode visible) (json-encode (visible-messages reopened)))
          "the in-memory context is what OMP rebuilds")

  # A later compaction of the reopened session updates the previous summary; the kept
  # tail's old usage is no anchor and the file lists carry over.
  (def again (new-agent reopened model))
  (script model (reply :stop (usage :input 20 :output 3) {:type :text :text (pad "four")}))
  (agent-turn again (pad "turn four"))
  (script model (reply :stop (usage :input 20 :output 3) {:type :text :text (pad "five")}))
  (agent-turn again "turn five")
  (def second (compact-context again :settings settings))
  (def update-request (get-in model [:summary 2]))
  (def update-text (first-text (get-in update-request [:messages 0])))
  (assert (has? update-text (string "<previous-summary>\nFIRST SUMMARY 1\n\n" files "\n</previous-summary>\n\n")))
  (assert (has? update-text "Update existing handoff summary"))
  (assert (string/has-prefix? "<conversation>\n[User]: turn three" update-text) "the old kept tail is summarized now")
  (assert (= 23 (second :tokens-before)))
  (assert (= (string "UPDATED SUMMARY 3\n\n" files) (second :summary)))
  (def final (omp-session-context (omp-read-session path)))
  (assert (has? (first-text (get-in final [:entries 0 :message])) "UPDATED SUMMARY 3"))
  (assert (= "turn five" (first-text (get-in final [:entries 1 :message]))))
  (assert (= (json-encode (visible-messages reopened))
             (json-encode (visible-messages (open-omp-context path :dirs dirs)))))
  (assert (nil? (compact-context again :settings settings)) "nothing left to summarize")

  # --- manual compaction with instructions, on a JDN-logged context ------------------
  (def log (string dir "/history.jdn"))
  (def jdn (open-context log))
  (def manual-model (new-model))
  (def manual (new-agent jdn manual-model))
  (script manual-model (reply :stop small {:type :text :text (pad "one")}) (reply :stop small {:type :text :text "two"}))
  (agent-turn manual (pad "first"))
  (agent-turn manual "second")
  (def manual-result (compact-context manual :instructions "Focus on the parser" :settings {:keep-recent-tokens 100 :short-summary false}))
  (assert (= 1 (length (manual-model :summary))) "no short summary when disabled")
  (assert (nil? (manual-result :short-summary)))
  (assert (string/has-suffix? "\n\nAdditional focus: Focus on the parser"
                              (first-text (get-in (manual-model :summary) [0 :messages 0]))))
  (assert (= "FIRST SUMMARY 1" (manual-result :summary)) "no files, no <files> block")
  (assert (= (json-encode (visible-messages jdn)) (json-encode (visible-messages (open-context log))))
          "the JDN log replays the compaction")
  (script manual-model (reply :stop small {:type :text :text "three"}))
  (agent-turn manual (pad "third"))
  # Keep exactly the last turn.
  (def last-turn (+ ;(map |(estimate-tokens [($ :message)]) (array/slice (jdn :history) -3))))
  (compact-context manual :settings {:keep-recent-tokens last-turn :short-summary false})
  (assert (= 4 (get-in jdn [:compaction :first-kept])))
  (assert (has? (first-text (get-in (manual-model :summary) [1 :messages 0])) "<previous-summary>\nFIRST SUMMARY 1\n</previous-summary>")
          "in memory, the previous summary is the context's own")

  # --- overflow: compact, then ask once more -------------------------------------------
  (def overflow-model (new-model))
  (def overflow-ctx (new-context))
  (def overflowing (new-agent overflow-ctx overflow-model))
  (put overflowing :hooks (compaction-hooks overflowing :settings {:keep-recent-tokens 10} :window 200000))
  (script overflow-model (reply :stop small {:type :text :text (pad "one")}) (reply :stop small {:type :text :text (pad "two")}))
  (agent-turn overflowing (pad "first"))
  (agent-turn overflowing (pad "second"))
  (def too-long (merge (reply :error (usage) )
                       {:error-message "prompt is too long: 250000 tokens > 200000 maximum"
                        :failure (classify-error 400 `{"error":{"message":"prompt is too long: 250000 tokens > 200000 maximum"}}`)}))
  (script overflow-model too-long (reply :stop small {:type :text :text "recovered"}))
  (def events @[])
  (def outcome (agent-turn overflowing "third" :on-event |(array/push events $)))
  (assert (= :complete (outcome :status)) (string/format "%j" outcome))
  (assert (= "recovered" (get-in outcome [:message :content 0 :text])))
  (assert (= 2 (length (overflow-model :summary))))
  (def retried (last (overflow-model :main)))
  (assert (has? (first-text (first (retried :messages))) "<summary>\nFIRST SUMMARY 1"))
  (assert (= "third" (first-text (last (retried :messages)))))
  (assert (deep= @[[:start :overflow] [:end :overflow]]
                 (seq [e :in events :when (= :compaction (e :type))] [(e :phase) (e :reason)])))
  # A second overflow is the turn's error: one compaction, one retry.
  (script overflow-model too-long too-long)
  (def summaries-before (length (overflow-model :summary)))
  (def failed (agent-turn overflowing "fourth"))
  (assert (= :error (failed :status)))
  (assert (= 2 (- (length (overflow-model :summary)) summaries-before)))
  (assert (zero? (length (overflow-model :replies))))

  # --- threshold: compacted before the next request is sent ---------------------------
  (def threshold-model (new-model))
  (def threshold-ctx (new-context))
  (def watched (new-agent threshold-ctx threshold-model))
  (put watched :hooks (compaction-hooks watched :window (fn [] 2000)))
  (assert (= 1700 (compaction-threshold 2000 {})))
  (script threshold-model (reply :stop small {:type :text :text (pad "one")})
          (reply :stop (usage :input 5000 :output 10) {:type :text :text (pad "two")}))
  (agent-turn watched (pad "first"))
  (assert (zero? (length (threshold-model :summary))) "under the threshold")
  (agent-turn watched (pad "second"))
  (assert (zero? (length (threshold-model :summary))) "compaction waits for the next request")
  (script threshold-model (reply :tool-use small (tool-call "t1" "read" {:path "x"}))
          (reply :stop small {:type :text :text "done"}))
  (def threshold-events @[])
  (assert (= :complete ((agent-turn watched "third" :on-event |(array/push threshold-events $)) :status)))
  (assert (= 2 (length (threshold-model :summary))) "compacted once, not again mid-turn")
  (def sent (get-in threshold-model [:main 2]))
  (assert (has? (first-text (first (sent :messages))) "<summary>\nFIRST SUMMARY 1"))
  (assert (= "third" (first-text (last (sent :messages)))))
  (assert (= :threshold ((find |(= :compaction ($ :type)) threshold-events) :reason)))

  # --- a split turn: the turn's prefix is summarized on its own ----------------------
  (def split-model (new-model))
  (def split-ctx (new-context))
  (def splitting (new-agent split-ctx split-model))
  (script split-model
          (reply :tool-use small {:type :text :text (pad "step 1")} (tool-call "s1" "read" {:path "a"}))
          (reply :tool-use small {:type :text :text (pad "step 2")} (tool-call "s2" "read" {:path "b"}))
          (reply :tool-use small {:type :text :text (pad "step 3")} (tool-call "s3" "edit" {:path "a"}))
          (reply :stop small {:type :text :text (pad "finished")}))
  (agent-turn splitting "do the long thing")
  (def split-prep (prepare-compaction split-ctx {:keep-recent-tokens 200}))
  (assert (split-prep :split))
  (assert (= :assistant (get-in split-ctx [:history (split-prep :first-kept) :message :role])))
  (def split-result (compact-context splitting :settings {:keep-recent-tokens 200 :short-summary false}))
  (def prefix-request (find |(has? (first-text (get-in $ [:messages 0])) "Turn prefix too large") (split-model :summary)))
  (assert prefix-request)
  (assert (= 8192 (prefix-request :max-tokens)) "min(0.5 x reserve, 16384)")
  (assert (string/has-prefix? "<conversation>\n[User]: do the long thing" (first-text (get-in prefix-request [:messages 0]))))
  (assert (= 1 (length (split-model :summary))) "no history before the turn: no history request")
  (assert (string/has-prefix? "No prior history.\n\n---\n\n**Turn Context (split turn):**\n\nPREFIX SUMMARY" (split-result :summary)))
  (def split-visible (visible-messages split-ctx))
  (assert (= :assistant ((split-visible 1) :role)) "the kept tail starts at an assistant turn")
  (def calls (seq [m :in split-visible :when (= :assistant (m :role)) b :in (m :content) :when (= :tool-call (b :type))] (b :id)))
  (def results (seq [m :in split-visible :when (= :tool-result (m :role))] (m :id)))
  (assert (deep= calls results) "every kept call keeps its result")

  # A failed summary changes nothing.
  (def broken-ctx (new-context))
  (def broken-model (new-model))
  (def broken (new-agent broken-ctx broken-model))
  (script broken-model (reply :stop small {:type :text :text (pad "x")}) (reply :stop small {:type :text :text (pad "y")}))
  (agent-turn broken (pad "a"))
  (agent-turn broken (pad "b"))
  (put broken :call (fn [request on-event] {:role :assistant :content [] :stop :error :error-message "boom" :usage (usage)}))
  (assert (has? (try (compact-context broken :settings {:keep-recent-tokens 10}) ([err] err)) "Summarization failed: boom"))
  (assert (nil? (broken-ctx :compaction))))

(print "Compaction tests passed")
