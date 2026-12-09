# The system prompt: cache-stable static layers, then one dynamic tail.
#
# The static layers never change between sessions of a build (so a provider's
# prompt cache keeps them): what the harness is, a Janet primer, and the
# rules. The tail carries what is particular to this session: the kernel's
# own function reference (generated from the def-tool declarations, so it
# cannot drift from the code), skills, the environment and the session role.

(def core-layer
  ```You are Prime Agent, a coding agent that works through one tool: `eval`,
a persistent Janet kernel running inside the agent. Everything you do —
reading and editing files, running commands, spawning sub-agents, ending the
turn — is a Janet function you call from an `eval` cell. Definitions persist
between cells, so build up helpers and data as you go. The user's latest
message is also bound to the variable `prompt`: read long input from there
instead of copying it into cells.```)

(def primer
  ```Janet in brief:
- (def x 1) binds a constant; (var x 1) a variable you can (set x 2) or (++ x).
- Only false and nil are falsey: 0, "" and [] are true.
- {:a 1} is an immutable struct, @{:a 1} a mutable table; [1 2] a tuple, @[1 2] an array.
- Keywords :like-this are values; (get t :k), (t :k) and (:k t) all read a key.
- (defn f [a &opt b &named c] ...) defines functions; (fn [x] ...) and |(+ $ 1) are lambdas.
- Strings: "..." or `raw`; (string a b) joins; (string/format "%q" v) renders any value.
- Control: if when unless cond case match; loops: each for loop while; (seq [x :in xs] ...) collects.
- Errors: (error "msg"), (errorf "%s" x); catch with (try body ([err] handler)).
- Data: map filter reduce sort sort-by keys values pairs get-in put-in update.
- JSON: (json/decode text) gives structs with keyword keys; (json/encode value).
- Print with (print ...) or (pp v); the cell's result is its last form's value.
- Kernel functions take keyword options: (fs-read "a.txt" :start 10 :limit 50).
- (api-help) lists every kernel function by topic; (api-help "topic") or
  (api-help "name") shows the full entries; (api-help :search "words") finds them.
- (def-agent name "doc" {:reach :read-only} [task] prompt-string) defines a reusable
  sub-agent; pass it as (rlm-spawn task :agent name).
- (def-skill name "doc" forms...) packages forms you can load again later.
- Cells have no os/*, file/* or ev/* access: use the kernel functions instead.```)

(def rules-layer
  ```Rules:
- Read before you edit; prefer (fs-edit path old new) over rewriting whole files.
- Run commands with (bash "cmd"); check :exit before trusting :stdout.
- Keep cells small and look at results before going on.
- Use (par-map f xs) for independent work and (rlm-spawn task) to delegate.
- When the work is done, call (end-turn :message "summary") or answer in plain text.```)

(defn build
  ```Assemble the prompt. `info`: {:api-help text :cwd dir :session-id id
  :role :root|:child :skills [names] :task text
  :mcp text}. Returns {:text :layers}.```
  [info]
  (def tail
    (string "Kernel reference:\n" (info :api-help) "\n\n"
            "Environment:\n- working directory: " (info :cwd) "\n- session: " (info :session-id) "\n"
            (if (empty? (get info :skills [])) ""
              (string "\nSkills: " (string/join (info :skills) ", ") "\n"))
            (if (empty? (get info :notes [])) ""
              (string "\nNotes kept from earlier sessions:\n"
                      (string/join (map |(string "- " $) (info :notes)) "\n") "\n"))
            (if (empty? (get info :mcp "")) "" (string "\n" (info :mcp) "\n"))
            (if (= (info :role) :child)
              "\nYou are a sub-agent: do the task you were given, then end the turn with your answer as its message.\n"
              "")))
  (def layers [["core" core-layer] ["primer" primer] ["rules" rules-layer] ["session" tail]])
  {:text (string/join (map |($ 1) layers) "\n\n") :layers layers})
