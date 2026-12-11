# The summary of a branch the conversation leaves (pa-core
# `session_engine/branch_summarization.rs`): when a tree move asks for one,
# the entries of the old branch back to its common ancestor with the target
# are written out as a conversation, the model summarizes them by a fixed
# structure, and the summary (behind a preamble) becomes a `branch_summary`
# entry under the target's new leaf, which reaches the model as a user
# message (src/transcript.janet `row-message`).

(import ./ai/providers :as providers)
(import ./transcript :as transcript)

(def preamble
  "How a branch summary opens."
  "The user explored a different conversation branch before returning here.\nSummary of that exploration:\n\n")

(def prompt
  "The structure the model summarizes a branch by."
  "Create a structured summary of this conversation branch for context when returning later.\n\nUse this EXACT format:\n\n## Goal\n[What was the user trying to accomplish in this branch?]\n\n## Constraints & Preferences\n- [Any constraints, preferences, or requirements mentioned]\n- [Or \"(none)\" if none were mentioned]\n\n## Progress\n### Done\n- [x] [Completed tasks/changes]\n\n### In Progress\n- [ ] [Work that was started but not finished]\n\n### Blocked\n- [Issues preventing progress, if any]\n\n## Outstanding Work\n- [Running subagents: name / task / status (recovery pointer: (job-list :kind \"agents\"))]\n- [Background bash handles: command / status (recovery: the [bash-done] notification; a lost handle cannot be re-awaited)]\n- [Active heartbeats and the goal: schedule / objective (recovery pointers: (event-list) and (goal))]\n- [Or \"(none)\" if nothing is in flight]\n\n## Key Decisions\n- **[Decision]**: [Brief rationale]\n\n## Next Steps\n1. [What should happen next to continue this work]\n\nKeep each section concise. Preserve exact file paths, function names, and error messages.")

(def- summarizer-system
  "You write structured summaries of a coding agent's conversation branches. Do not invent anything.")

(defn collect
  ```The entries of the branch ending at `old-leaf` back to (not including)
  its common ancestor with the path to `target-id`, oldest first.```
  [rows old-leaf target-id]
  (def on-target (tabseq [r :in (transcript/branch rows target-id)] (r :id) true))
  (filter |(not (on-target ($ :id))) (transcript/branch rows old-leaf)))

(defn request-text
  ```The summarizer's request for `entries`: the conversation, then the
  instructions (`custom` added as an additional focus, or in their place
  with `replace`); nil when the entries hold no message to summarize. A
  cell's result stays with the call that made it, so results are left out.```
  [entries custom &opt replace]
  (def parts
    (keep (fn [r]
            (when-let [m (transcript/row-message r)]
              (case (m :role)
                :user (string "[User]: " (m :text))
                :assistant (string/join (filter |(not (empty? $))
                                                [(if (empty? (get m :text "")) "" (string "[Assistant]: " (m :text)))
                                                 ;(map |(string "[Assistant tool calls]: eval(" ($ :code) ")") (get m :calls []))])
                                        "\n")
                nil)))
          entries))
  (unless (empty? parts)
    (string "<conversation>\n" (string/join parts "\n\n") "\n</conversation>\n\n"
            (cond (and replace custom) custom
                  (and custom (not (empty? custom))) (string prompt "\n\nAdditional focus: " custom)
                  prompt))))

(defn generate
  ```Summarize `entries` on `target` (`script` drives the faux model;
  `custom` and `replace` as `request-text` reads them).
  Returns {:summary :usage}; an empty branch's summary says there was
  nothing to summarize.```
  [target entries &named custom replace script]
  (if-let [text (request-text entries custom replace)]
    # A helper call: the turn the user waits on is admitted first.
    (let [turn (providers/stream-turn target {:system summarizer-system :max-tokens 4096 :priority :helper
                                              :messages [{:role :user :text text}] :script script})]
      {:summary (string preamble (get-in turn [:message :text] "")) :usage (turn :usage)})
    {:summary "No content to summarize" :usage nil}))
