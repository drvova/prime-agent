# What becomes of a session's work when the lifetime that ran it ended
# without settling it (`pa_core::session::revival`): the daemon died under
# a turn, and the next daemon revives the session.
#
# - How far the turn got (`transcript-evidence`): a turn saves its prompt
#   first and its rows as it goes, so the rows saved since the turn was
#   picked up say whether its prompt was saved and whether its final answer
#   was. Nothing saved: the task runs again as it was queued. Its prompt
#   saved but no answer: it continues from the transcript behind one notice
#   (`turn-interrupted-notice`), its prompt not recorded again. Its answer
#   saved: it is over.
# - A daemon that died under the turn (`host-death`): the first time, the
#   turn is run again (or continued); a second death in a row under the same
#   turn settles it as failed instead (the lanes' attempt count).
# - The calls it left without a result (`interrupted-call-results`): the
#   next lifetime answers each once, before the session adopts the
#   transcript. A call whose cell provably only reads files (`read-only-rerun`)
#   is run again outside the kernel and answered with what it read; any other
#   with a result that says its outcome is unknown and lists what is known:
#   what the kernel functions its code names can have done outside the
#   kernel, and the programs stopped with the session. A call the session has
#   moved on from (a later prompt the model was shown) is left alone.

(import ./transcript :as transcript)
(import ./dsl :as dsl)
(import ./tools :as tools)
(import ./kernel/policy :as policy)

(def turn-interrupted-notice
  "The notice a continued turn opens with."
  "[turn-interrupted]\n\nThe daemon hosting this session restarted while your previous turn was running. Everything above was saved; a reply that was in flight was lost, and a tool call that was running was answered after the restart: one that only read files was run again, any other was not and its result says what is known of it (check what it changed before you repeat it). Continue the interrupted turn from where it stopped.")

(defn rust-reaped-key
  ```Where the count of programs the Rust daemon's commands left running in
  session `id`, stopped by the import (src/agent_state.janet), waits for the
  session's revival to name them in its interrupted turn's notice
  (runtime/revive takes it).```
  [id]
  (string "revival/rust-reaped/" id))

(def rust-notice-type
  "The row a Rust notice turn (an empty-prompt task) starts with: the inbox row it delivers."
  "agent_message")

(defn transcript-evidence
  ```How far the turn picked up at `picked-up-ms` got in the transcript
  `rows`: :unstarted (none of its rows were saved), :interrupted (its
  prompt was, its final answer was not) or :answered. The turn starts with
  a user message, or with a custom message of `custom-type` when given (an
  injected prompt).```
  [rows picked-up-ms &opt custom-type]
  (var verdict :unstarted)
  (each row rows
    (def at (transcript/iso-ms (row :timestamp)))
    (when (and at (>= at picked-up-ms))
      (def role (get-in row [:message :role]))
      (def prompt? (if custom-type
                     (and (= (row :type) "custom_message") (= (row :customType) custom-type))
                     (and (= (row :type) "message") (= role "user"))))
      (set verdict
           (cond
             (= verdict :unstarted) (if prompt? :interrupted :unstarted)
             (= (row :type) "message")
             # An assistant row that asks for tools is mid-turn; any other
             # assistant row is the turn's last word.
             (if (and (= role "assistant") (not= (get-in row [:message :stopReason]) "toolUse")) :answered :interrupted)
             verdict))))
  verdict)

(defn host-death
  ```A daemon died under a session's turn: the message its crash record
  carries (kind daemon_restart) and what becomes of the turn (:replay or
  :settle), given the transcript's evidence (nil when no picked-up turn is
  on record) and how many daemon deaths in a row caught it before.```
  [evidence prior-deaths]
  (cond
    (= evidence :answered)
    ["the daemon stopped as this session's turn was ending; its answer was already saved, so the session was rebuilt from its transcript and the turn was not started again" :replay]
    (and (= evidence :interrupted) (zero? prior-deaths))
    ["the daemon stopped while this session's turn was running; the session was rebuilt from its transcript and the turn continues from what was saved" :replay]
    (zero? prior-deaths)
    ["the daemon stopped while this session's turn was running; the session was rebuilt from its transcript and the turn was started again" :replay]
    ["the daemon stopped again while this session's turn was running; the session was rebuilt from its transcript and the turn was not started again" :settle]))

(def- effect-names
  "What a call's code can have done outside the kernel, by the kernel functions it names."
  {"bash" :program "fs-write" :file "fs-edit" :file "edit" :file
   "rlm-spawn" :subagent "rlm-create-session" :subagent
   "mcp-call" :network "mcp-call-tool" :network "web-read" :network "web-search" :network})

(def- effect-order [:program :file :subagent :network])

(def- name-grammar
  (peg/compile ~{:name (some (+ (range "az" "AZ" "09") (set "-!?*/<>=+%_")))
                 :main (any (+ (<- :name) 1))}))

(defn- effect-line [effect reaped]
  (case effect
    :program (string "it runs `bash`: a command it started may have done part of its work; "
                     (case reaped
                       0 "commands still running were stopped with the session, except in a persistent shell"
                       1 "1 program the session's commands left running was stopped with the session"
                       (string reaped " programs the session's commands left running were stopped with the session")))
    :file "it writes files (`fs-write` or `fs-edit`): each write replaces its file whole, so a file it wrote holds its old text or its new, never part of either; read the files to see which writes landed"
    :subagent "it spawns subagents: one it spawned may exist and may still be running; see `(rlm-list-subagents)`"
    :network "it calls an MCP tool or the web: a request it sent may have reached the other side; check there before you send it again"))

(def- reads {'fs-read tools/fs-read 'fs-grep tools/fs-grep 'fs-find tools/fs-find})

(defn read-only-rerun
  ```The re-run of interrupted `eval` calls for a session in `scope` under the
  call policy `policy-spec` (src/kernel/policy.janet): a function of a
  cell's code that answers [:ok text] with what it read, [:failed text]
  ending in the error of the read that failed (where the cell would have
  stopped: nothing after it runs), or nil when the code is not proven
  read-only or the policy refused one of its reads. The cell is read as
  data, never evaluated, and accepted only when every form is a call of
  `fs-read`, `fs-grep` or `fs-find` with literal arguments; the reads run
  through the kernel's own tools without a kernel, so nothing of the ended
  lifetime is needed.```
  [scope policy-spec]
  (def admit (policy/policy-fn (or policy-spec {})))
  (fn [code]
    (def [parsed forms] (if (string? code) (protect (parse-all code)) [false nil]))
    (var refused false)
    (when (and parsed (not (empty? forms))
               (all |(and (= :tuple (type $)) (= :parens (tuple/type $)) (reads (first $))
                          (all (fn [a] (or (string? a) (buffer? a) (number? a) (keyword? a) (boolean? a) (nil? a))) (slice $ 1)))
                    forms))
      (def ctx {:scope scope :kernel @{}
                :policy (fn [call] (def v (admit call)) (unless (= v true) (set refused true)) v)})
      (def sections @[])
      (var failed false)
      (each form forms
        (unless failed
          (def [ok v] (protect ((dsl/bind-tool (reads (first form)) ctx) ;(slice form 1))))
          (cond
            refused (break)
            ok (array/push sections (if (bytes? v) (string v) (string/format "%q" v)))
            (do (array/push sections (string (first form) " failed: " v)) (set failed true)))))
      (unless refused
        [(if failed :failed :ok) (string/join sections "\n\n")]))))

(defn interrupted-call-results
  ```The results to save for each tool call of the branch's last assistant
  turn that has none: [messages counts], one toolResult message each, in call
  order, and how many calls were answered by class (outcome_unknown, and
  each effect class its code names: program, file, subagent, network).
  `branch` is the active branch's rows, oldest first; `end` how the previous
  lifetime ended (:daemon-restart, :crashed or :stopped); `reaped` how many
  programs its commands left running were stopped after it ended; `ms` the
  results' time; `rerun` (from `read-only-rerun`) runs a read-only `eval`
  call again, counted as rerun.```
  [branch end reaped ms &named rerun]
  (def counts @{})
  (def last-at (last (filter |(and (= (get-in branch [$ :type]) "message") (= (get-in branch [$ :message :role]) "assistant"))
                             (range (length branch)))))
  (def assistant (when last-at (get-in branch [last-at :message])))
  (cond
    (or (nil? assistant) (not= (assistant :stopReason) "toolUse")) [@[] counts]
    # Anything else the model reads after it: the session moved on.
    (some |(or (index-of ($ :type) ["custom_message" "compaction" "branch_summary"])
               (and (= ($ :type) "message") (not= (get-in $ [:message :role]) "toolResult")))
          (slice branch (inc last-at)))
    [@[] counts]
    (let [answered (tabseq [r :in (slice branch (inc last-at))] (get-in r [:message :toolCallId]) true)
          cause (case end
                  :daemon-restart "The daemon hosting this session stopped"
                  :crashed "This session crashed"
                  "This session stopped")
          results @[]]
      (each block (if (indexed? (assistant :content)) (assistant :content) [])
        (when (and (= (block :type) "toolCall") (not (answered (block :id))))
          (def name (get block :name ""))
          (def code (get-in block [:arguments :code] ""))
          (def read (when (and rerun (= name "eval")) (rerun code)))
          (if read
            (do
              (update counts "rerun" |(inc (or $ 0)))
              (array/push results
                          {:role "toolResult" :toolCallId (block :id) :toolName name
                           :content [{:type "text"
                                      :text (string "[rerun] " cause " while this `" name "` call ran and its result was lost. Its code only reads files, so it was run again after the restart, outside the kernel (whose definitions are gone); what it read:\n\n"
                                                    (read 1))}]
                           :details {:outcome "rerun"} :isError (= (read 0) :failed) :timestamp ms}))
            (do
              (def named (tabseq [n :in (peg/match name-grammar (if (string? code) code ""))
                                  :when (effect-names n)]
                           (effect-names n) true))
              (def effects (filter named effect-order))
              (each e effects (update counts (string e) |(inc (or $ 0))))
              (def known (if (empty? effects)
                           ["its code names no kernel function that acts outside the kernel (`bash`, file writes, subagents, MCP or web)"]
                           (map |(effect-line $ reaped) effects)))
              (update counts "outcome_unknown" |(inc (or $ 0)))
              (array/push results
                          {:role "toolResult" :toolCallId (block :id) :toolName name
                           :content [{:type "text"
                                      :text (string "[outcome-unknown] " cause " while this `" name "` call ran, so its outcome is unknown: it may have run in part, in full or not at all, and its result was lost. It was not run again: check its effects before you run it again.\n\nWhat is known:\n- "
                                                    (string/join known "\n- "))}]
                           :details {:outcome "unknown"} :isError true :timestamp ms})))))
      [results counts])))
