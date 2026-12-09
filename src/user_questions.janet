# `ask`: a cell asks the user a question and waits for the answer inside the
# turn (pa-core's `prompts/capabilities/user.md`, the free-text and choice
# forms). The question goes to the session's interaction hub through the
# host call "user.ask" (the daemon's: src/runtime/interaction.janet); one
# question is open at a time. When nobody can answer (no client that takes
# questions is attached: a headless run, a sub-agent) it returns at once
# with status "no_user" and the default.

(use ./dsl)

(def-tool ask
  ```Ask the user and wait inside the turn, for a decision only the user can
  make or a step only the user can take. `choices` (a list of at least two
  strings) makes it a choice question; the user may still type an answer of
  their own. :multi true lets them pick several. :default is the answer on a
  timeout or when nobody can answer; :timeout is in seconds. Returns {:status
  :answer}: :status "answered", "declined", "timed_out" or "no_user" (at
  once, with the default: decide reversible choices yourself and report open
  questions in your final answer).```
  {:effect :exec}
  [question :string &opt choices [:maybe [:array :string]] &named multi [:boolean false] default [:maybe :any]
   timeout [:maybe :number]]
  (when (and choices (< (length choices) 2)) (error "ask: choices must hold at least two answers"))
  ((ctx :host-call) "user.ask" {:question question :choices choices :multi multi :default default
                                :timeout timeout}))
