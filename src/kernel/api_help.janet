# `(api-help [topic] :search query :limit n)`: the kernel API reference, read
# from inside a cell.
#
# Ported from pa-core's `api_help.rs` and the capability reference
# (`prompts/capabilities/`). The reference is generated from the def-tool
# declarations, so it cannot drift from the code: a topic is a group of
# functions with a short introduction, and each function's entry is its call
# signature and docstring. Without an argument it lists every topic with each
# function's call form (the system prompt carries this); with a topic's name,
# the topic's introduction and its functions' entries; with a function's
# name, that function's entry. `:search` ranks the entries by how well they
# match the query's words (BM25) and shows the best `:limit` of them.

(import ../dsl :as dsl)

(def topics
  ```The reference's topics in the order the overview lists them: each a name,
  an introduction, and the function names (or name prefixes, ending in "-")
  it holds. A function no topic claims is listed under "other".```
  [["cells" "Cells, background jobs and concurrency. A cell runs until it ends or is stopped; `par-map` and `par` overlap work inside one cell; `job-spawn` runs code as a background cell, read and steered with `job-status`, `job-wait`, `job-cancel` and `job-list`. Each cell's computation is bounded by the session's step budget (`(session-info \"step-budget\")`)."
    ["par-map" "par" "job-"]]
   ["shell" "Commands. Each command runs in its own shell in the session's working directory: shell state (`cd`, variables) does not carry over, so chain with `&&` inside one command. A failing command is a result, not an error: check `:exit`. Read-only commands whose inputs are unchanged answer from the cache (`:cached`); a test run adds its typed summary (`:tests`); long progress output comes back condensed with its whole text under `:handle`. `(bash cmd :persistent true)` starts a command that outlives the cell and the turn: `shell-list`, `shell-tail` and `shell-kill` read and stop it."
    ["bash" "shell-"]]
   ["fs" "Files. Paths resolve against the session's working directory. Read before you edit: `fs-edit` replaces the one place its old text means and says how it matched; an edit of lines this session has not read carries a note. Generated files and lockfiles are refused unless `:force true`."
    ["fs-"]]
   ["session" "This session: its facts and step budget, the todo list, compaction, checkpoints of the workspace, images loaded into the context with `attach-image`, asking the user with `ask` (one question, or a form of `question`s, each choice made with `choice`), and ending the turn."
    ["session-info" "todo" "compact" "end-turn" "checkpoint" "attach-image" "ask" "question" "choice"]]
   ["transcript" "The conversation and paged-out output: an output too long for the conversation keeps its head and tail and a handle (`out:...`) that `output-read` reads; `history-read` reads or searches past sessions; `context-edit` drops results from what the model is sent, restores them and notes corrections on them (the transcript keeps every result)."
    ["output-read" "history-" "context-edit"]]
   ["goals" "A goal the session works toward across turns: `goal` starts it with an objective and budgets, reads it, and completes it once a judge agrees with the cited evidence."
    ["goal"]]
   ["subagents" "Sub-agents: `rlm-spawn` runs a child session on a task and returns its answer (or, with `:background true`, an id for `agent-wait`); `agent-send` and `agent-receive` talk to the family."
    ["rlm-" "agent-"]]
   ["harness" "The continual harness store: memories, notes, prompts, skills and subagent specs that outlive the turn and compaction, this session's own or (:global true) the cross-session ones; `refine` runs a refinement pass over them, and `better` deepens a prompt or checks a brief against the repository, with acceptance checks that run when the turn ends."
    ["harness-" "refine" "better"]]
   ["web" "Web search, page reading, capture to a png or pdf (`web-read` with `:save`, through a local Chrome or Chromium: the whole page, numbered marks on its interactive elements, a printed pdf) and crawling with the user's `web.crawl` identity; `web-automate` hands a browser task to the model the user's `web.crawl.ai` setting names, and is off until the user sets it. Every call ends with its cell; an untrusted turn is refused them."
    ["web-"]]
   ["rizin" "Reverse engineering with the installed rizin (0.7.4 or newer on PATH): `rz-open` starts a session on a binary, `rz-cmd` runs rizin command lines in it (`(rz-cmd s \"a?\")` prints rizin's own help), `rz-list` and `rz-close` list and end sessions. Without rizin, `rz-open` says how to install it: pass that to the user."
    ["rz-"]]
   ["events" "Events and timed prompts. `event-define` defines a source on the runtime's bus (a bus source with a payload schema, a timer or a folder watch) or subscribes this session to one, so each matching event starts a turn here instead of polling; with `:kind \"schedule\"` it runs a prompt later or on a schedule, and with `:kind \"heartbeat\"` a recurring prompt of your own (both kept by the daemon; without one they raise). `event-publish` publishes a bus source's event; `event-list` lists sources and subscriptions, or with `:kind` the scheduled jobs or heartbeats."
    ["event-"]]
   ["mcp" "External MCP servers: their tools are also kernel functions named `server/tool`, taking keyword arguments."
    ["mcp-"]]
   ["worktree" "Isolated checkouts for parallel work: create one, let a sub-agent work there, then diff, merge and remove it."
    ["worktree-"]]])

(def shell-reference
  ```What `bash` runs on (pa-core's prompts/capabilities/shell.md, "What
  `bash` is", as the Janet port has it): the shell topic's page ends with
  it.```
  ````
## What `bash` is

Commands run on a bash-compatible shell built into Prime Agent, and `$PRIME_AGENT_SHELL` is `builtin`. Bash's language works as written: pipelines, redirections, `&&` and `||`, loops, functions, arrays, `[[ ]]`, `$(...)`, `<(...)`, here-documents, `set -euo pipefail`. Only when the user's global settings ask for it (`"shell": "system"`, or a `shellPath`) do commands run on the machine's own shell program, and then nothing below applies.

- Built in, with no program started: the shell's builtins (`cd`, `echo`, `printf`, `test`, `read`, `export`, ...) and `basename cat chmod cp cut date dirname env find grep head jq ls mkdir mv printenv realpath rm rmdir sed seq sleep sort tac tail tee touch tr uname uniq wc which whoami xargs yes`, each with the common GNU options. An option one of them lacks is handed to the program of that name when the machine has one; with none the command fails with `... is not supported by Prime Agent's built-in <name>, and no <name> program is installed on this machine`: then use another option or the `fs-*` functions
- Anything else (`git`, `cargo`, `python`, `awk`, `curl`, ...) is a program found on `PATH` and started directly. A path runs the program even where the name is built in (`/bin/sleep 5`)
- `$$` is a job number, not a process id: it names no process to signal or watch. `$!` is a job number too: `wait` takes it, and `kill` ends a background job by it
- No signal reaches a script: `trap` keeps and lists handlers for signals (`trap -p`, `trap -l`) but never runs them. It runs `EXIT` as the script or a subshell ends, `ERR` where `set -e` would end the script, `DEBUG` before each simple command, `for` and `((...))`, and `RETURN` as a function or `.` returns; `set -E` and `set -T` pass them into functions and subshells as bash does. `umask`, `ulimit` and `suspend` are refused (they would change the daemon's process), and `exec cmd` runs `cmd` and ends the script
- Without the program of the same name: names and `sort` order by bytes, and `find` lists a directory's entries in the directory's order, as find does. `grep` and `sed` patterns take back-references (`\1`). `sed` takes GNU sed's commands, labels and branches (`:a`, `b`, `t`, `T`) and `-z` included, but not `--debug`; `find -exec`, `-execdir`, `-ok`, `-okdir` and `-delete` run their commands on this shell. `sed -i` replaces its file whole (other hard links keep the old text), keeping its mode
- A command may expand at most 1,000,000 brace words (`{1..N}`), 32 MiB in one word or variable, and 32 MiB of `$(...)` output; past that it fails with a message and the line it is on ends
- `jq` takes jq 1.7's options and prints as jq does, on a jq built into Prime Agent: numbers keep their spelling (`1.0`, `1.50`) until arithmetic makes a new one, JSON nested deeper than 256 levels is refused (jq 1.7's own parsing depth), and a filter's functions may call each other at most 50,000 deep. `--stream`, `--seq`, `input_line_number`, `?//`, look-around and inline flags (`(?i)`) in regular expressions work as in jq; `localtime` and `strflocaltime` read the shell's `TZ`; `import` and `include` find modules through `-L` (`~/.jq` when none is named) and a directive's `search`, and a `~/.jq` file is included in every filter. `-a`, `-C` and `--stream-errors` run on the `jq` program and need it installed
````)

(defn- claims? [entry name]
  (if (string/has-suffix? "-" entry) (string/has-prefix? entry name) (= entry name)))

(defn topic-of
  "The topic that holds the function `name` (\"other\" when none claims it)."
  [name]
  (or (some (fn [[topic _ claimed]] (when (some |(claims? $ name) claimed) topic)) topics) "other"))

(defn- by-topic
  "The tools grouped as the overview lists them: [[topic intro [tool ...]] ...], empty topics left out."
  [tools]
  (def groups
    (seq [[topic intro] :in [;topics ["other" "Functions the session added (skills, MCP and other modules)."]]
          :let [members (sort-by |($ :name) (filter |(= topic (topic-of ($ :name))) tools))]
          :unless (empty? members)]
      [topic intro members]))
  groups)

(defn overview
  "Every topic with each of its functions' call forms."
  [tools]
  (string/join
    (seq [[topic intro members] :in (by-topic tools)]
      (string "[" topic "] " (string/trimr (first (string/split ". " intro)) ".") ".\n"
              (string/join (map |(string "  " (dsl/signature $)) members) "\n")))
    "\n"))

(defn- words [text]
  (map string/ascii-lower (peg/match ~(any (+ (<- (some (+ (range "az" "AZ" "09") (set "-_/")))) 1)) text)))

(defn search
  ```The `limit` function entries that best match `query`'s words, ranked by
  BM25 over each entry's text; nil when none matches.```
  [tools query limit]
  (def docs (map |[(dsl/tool-doc $) (frequencies (words (string ($ :name) " " (dsl/tool-doc $))))] tools))
  (def n (length docs))
  (def avg (/ (sum (map |(sum (values ($ 1))) docs)) (max 1 n)))
  (def terms (distinct (words query)))
  (defn idf [t]
    (def df (count |(get-in $ [1 t]) docs))
    (math/log (+ 1 (/ (+ (- n df) 0.5) (+ df 0.5)))))
  (def k1 1.2)
  (def b 0.75)
  (def scored
    (seq [[text freq] :in docs
          :let [len (sum (values freq))
                score (sum (map (fn [t]
                                  (def f (get freq t 0))
                                  (* (idf t) (/ (* f (+ k1 1)) (+ f (* k1 (+ (- 1 b) (* b (/ len avg))))))))
                                terms))]
          :when (pos? score)]
      [score text]))
  (unless (empty? scored)
    (string/join (map |($ 1) (take limit (sort-by |(- ($ 0)) scored))) "\n\n")))

(defn reference
  ```The reference `api-help` prints: the overview without a topic; a topic's
  introduction and entries; a function's entry. An unknown name is an error
  that lists the topics.```
  [tools &opt topic]
  (def tool (find |(= ($ :name) topic) tools))
  (def group (find |(= ($ 0) topic) (by-topic tools)))
  (cond
    (nil? topic) (overview tools)
    tool (dsl/tool-doc tool)
    group (let [[name intro members] group]
            (string "# " name "\n\n" intro "\n\n" (string/join (map dsl/tool-doc members) "\n\n")
                    (if (= name "shell") (string "\n\n" (string/trim shell-reference)) "")))
    (errorf "api-help: no topic or kernel function %s (topics: %s)" topic
            (string/join (map first (by-topic tools)) ", "))))

(defn call
  ```api-help as a cell calls it with `args`: [], [topic], or [:search query]
  with an optional :limit (default 5), on the session's `tools`. `fact`
  (fn [name props]) hears each read (a count: never a topic or a query).```
  [tools args &opt fact]
  (def fact (or fact (fn [_ _])))
  (def [topic options] (if (or (empty? args) (keyword? (first args))) [nil args] [(first args) (slice args 1)]))
  (when (odd? (length options)) (error "api-help: an option needs a value"))
  (def o (struct ;options))
  (each k (keys o) (unless (index-of k [:search :limit]) (errorf "api-help: unknown option %v" k)))
  (when (and topic (o :search)) (error "api-help: pass a topic or :search, not both"))
  (when (and topic (not (string? topic))) (error "api-help: a topic is a string"))
  (if-let [query (o :search)]
    (let [limit (get o :limit 5)]
      (unless (string? query) (error "api-help: :search must be a string"))
      (unless (and (int? limit) (pos? limit)) (error "api-help: :limit must be at least 1"))
      (def found (search tools query limit))
      (fact "api_help.fact" {:kind (if found :found :missed)})
      (or found
          (string "api-help: nothing in the reference matches " (string/format "%j" query) ".\n"
                  (overview tools))))
    (do (fact "api_help.fact" {:kind :help})
      (reference tools topic))))
