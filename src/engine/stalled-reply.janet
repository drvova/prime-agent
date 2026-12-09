# Stalled final replies (pa-core session_engine/stalled_reply): a reply that
# ends the turn while the work it describes was never done. Open models end
# a turn early in two ways the provider reports as a clean stop: an
# announced action ("Let me run the tests now.") that never runs, and a tool
# call written as text in a model's own markup. The retry loop
# (engine/retry) continues such a run behind a guiding row, at most
# `max-recoveries` times per prompt. The check is deliberately narrow: a
# reply that reports, answers, offers options, asks something or waits on a
# job's done notice ends its turn as before.

(def max-recoveries "Stalled replies a prompt's run is continued behind a guiding row." 2)

(def- text-tool-call-markers
  ["<tool_call>" "</tool_call>" "<function=" "[TOOL_CALLS]" "<｜tool▁call" "<|tool_call"
   "<|tool_calls_section_begin|>" "<tool_code>" "```tool_code" "call:default_api"
   "<invoke name=" "\"name\": \"eval\"" "\"name\":\"eval\""])

(def- action-leads
  ["let me " "let's " "i'll " "i will " "i'm going to " "i am going to " "now i'll " "now i will "
   "now let me " "now, let me " "next i'll " "next, i'll " "next let me " "next, let me "])

(def- not-owed-words
  {"know" true "if" true "you" true "wait" true "waiting" true "once" true "when" true
   "after" true "notice" true "want" true "prefer" true})

(def guidance
  "The guiding row the continued run reads after a stalled reply, by kind."
  {:announced-action "[turn-recovery] Your reply said what you would do next and then ended the turn, so that step never ran. Take it now with an eval call. If the work is already finished, give the final answer instead; if you are waiting for a background job's done notice, say so in one line."
   :text-tool-call "[turn-recovery] Your reply contained a tool call written as text, so nothing ran: text is never executed. Call the eval tool through the function-calling interface, with the Janet code as its `code` argument. Do not repeat the text version."})

(def custom-type "The guiding row's custom type." "stalled_reply_recovery")

(defn- announces-action?
  ```Whether a reply's last non-empty line announces the model's own next
  step: its last sentence opens with an action lead and is no question,
  condition, hand-off or wait, or the line ends in a colon.```
  [line]
  (def trimmed (string/trimr (string/triml line "*_-#> \t") "*_ \t"))
  (cond
    (string/has-suffix? "?" trimmed) false
    (string/has-suffix? ":" trimmed) true
    (let [lower (string/replace-all "’" "'" (string/ascii-lower trimmed))
          body (string/trimr lower ".!")
          ends (keep |(string/find-all $ body) [". " "! "])
          at (max -1 ;(map |(if (empty? $) -1 (last $)) ends))
          sentence (if (neg? at) body (string/triml (string/slice body (+ at 2))))]
      (and (truthy? (find |(string/has-prefix? $ sentence) action-leads))
           (not (find |(not-owed-words $)
                      (peg/match ~(any (+ (<- (some (+ (range "az" "AZ" "09" "\x80\xff") "'"))) 1)) sentence)))))))

(defn of
  ```Whether `reply` (a provider turn {:message :stop}) stalled: :text-tool-call,
  :announced-action, or nil. Only a clean stop with visible text and no call
  can.```
  [reply]
  (def m (get reply :message {}))
  (when (and (= (reply :stop) :stop) (empty? (get m :calls [])))
    (def text (get m :text ""))
    (cond
      (find |(string/find $ text) text-tool-call-markers) :text-tool-call
      (let [lines (filter |(not (empty? $)) (map string/trim (string/split "\n" text)))]
        (and (not (empty? lines)) (announces-action? (last lines))))
      :announced-action)))
