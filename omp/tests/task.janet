# OMP's todo, ask and task tools (agent/todo.janet, agent/ask-tool.janet, agent/task.janet)
# on the native machinery: todo's ops, auto-start rules and summary text, persisted in the
# session and restored on reopen; ask's restricted HTML forms mapped onto the cell's questions
# and answered by a scripted answerer, with OMP's result texts; task's agent definitions,
# subagents with roles, yield, read-only agents, isolated worktrees and the depth limit,
# driven by the prompt-scripted fixture model (tests/http-server.janet).
(def port (or (os/getenv "OMP_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def base (string (or (os/getenv "TMPDIR") "/tmp") "/omp-task-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
(defn remove-tree [p]
  (when (= :directory (os/lstat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/lstat p) (os/rm p)))
(defn has? [text part] (truthy? (string/find part text)))

# ---------------------------------------------------------------------------- todo

(defn todo-call [ctx args] (try [true (run-todo ctx args)] ([err] [false (string err)])))
(defn ok [ctx args]
  (def [success text] (todo-call ctx args))
  (assert success (string/format "%q => %s" args text))
  text)
(defn fails [ctx args]
  (def [success text] (todo-call ctx args))
  (assert (not success) (string/format "%q should fail: %s" args text))
  text)

(def ctx (new-context))
(assert (= "Todo list is empty." (ok ctx {:op "view"})))
# init: phases in order; the earliest pending task starts.
(assert (= ``Remaining items (3):
  - Read config [in_progress] (Investigate)
  - Reproduce bug [pending] (Investigate)
  - Patch parser [pending] (Fix)
Overall: 0/3 done, 3 open.
Active phase 1/2 "Investigate" (0/2).
  Investigate:
    - [ ] Read config (in progress)
    - [ ] Reproduce bug
  Fix:
    - [ ] Patch parser``
           (ok ctx {:op "init" :list [{:phase "Investigate" :items ["Read config" "Reproduce bug"]}
                                      {:phase "Fix" :items ["Patch parser"]}]})))
# done advances the pointer to the next pending task.
(assert (has? (ok ctx {:op "done" :task "Read config"}) "  - Reproduce bug [in_progress] (Investigate)"))
# Done out of order: the pointer stays behind and says why; nothing is reopened.
(def ahead (ok ctx {:op "done" :task "Patch parser"}))
(assert (has? ahead "Overall: 2/3 done, 1 open.\nActive phase 1/2 \"Investigate\" (1/2) — the in-progress pointer auto-advances") ahead)
(assert (has? ahead "    - [X] Patch parser") ahead)
# A missing task (by index or ID) fails the whole call, quoting the open tasks; nothing changes.
(def missing (fails ctx {:op "done" :task ["Reproduce bug" "task-1"]}))
(assert (string/has-prefix? `Errors: Task "task-1" not found; Tasks are referenced by their exact text, not by index or ID (task-1). Open tasks: "Reproduce bug"
Remaining items (1):` missing) missing)
(assert (has? (ok ctx {:op "view"}) "Reproduce bug [in_progress]") "the failed batch left the list as it was")
# append without a phase goes to the active task's phase; duplicates are refused.
(assert (has? (ok ctx {:op "append" :items ["Write repro test"]}) "  - Write repro test [pending] (Investigate)"))
(assert (has? (fails ctx {:op "append" :items ["Write repro test"]}) `Task "Write repro test" already exists`))
(assert (has? (ok ctx {:op "append" :phase "Ship" :items ["Tag release"]}) "  Ship:\n    - [ ] Tag release"))
# start moves the single in-progress mark; two at once are refused.
(assert (has? (ok ctx {:op "start" :task "Tag release"}) "Active phase 3/3 \"Ship\" (0/1)."))
(assert (has? (fails ctx {:op "start" :task ["Tag release" "Reproduce bug"]}) "start takes a single task"))
# A flattened list of task texts splits on its separators; drop closes without completing.
(def dropped (ok ctx {:op "drop" :task "Reproduce bug; Write repro test"}))
(assert (has? dropped "    - [ ] Reproduce bug (dropped)") dropped)
(assert (has? dropped "Overall: 4/5 done, 1 open.") dropped)
# rm by phase empties it; all closed reads "none".
(assert (has? (ok ctx {:op "rm" :phase "Ship"}) "Remaining items: none."))
(assert (has? (fails ctx {:op "rm" :phase "Nope"}) `Phase "Nope" not found`))
(assert (has? (fails ctx {:op "init" :list [{:phase "A" :items ["x" "x"]}]}) `Duplicate task "x" in init list`))
(assert (has? (fails ctx {:op "init" :items [`{"phase":"A"}`]}) "Task entries must be plain strings"))
# A missing op is inferred from an unambiguous payload; flat items land in "Tasks".
(def fresh (new-context))
(assert (has? (ok fresh {:items ["a" "b"]}) "  - a [in_progress] (Tasks)"))
(assert (has? (fails fresh {:task "a"}) "Invalid todo arguments"))
(assert (= "Todo list cleared." (ok fresh {:op "rm" :task ["a" "b"]})))

# Persistence: an OMP session reopens with the list; an OMP session written by OMP itself
# restores from its todo tool results; the older {:items} shape reads as phases.
(os/mkdir base)
(def legacy (new-context))
(put legacy :todos {:items [{:id "1" :text "old" :status "done" :phase "Q"} {:id "2" :text "new" :status "pending"}]})
(assert (string/has-prefix? "Remaining items (1):\n  - new [pending] (Tasks)\nOverall: 1/2 done" (ok legacy {:op "view"})))
(def dirs (merge (data-dirs :env {"HOME" base} :cwd base) {:session-dir-override (string base "/sessions")}))
(def session-ctx (open-session-context nil :dirs dirs))
(ok session-ctx {:op "init" :items ["kept"]})
(record-entry session-ctx {:role :user :content [{:type :text :text "hi"}]})
(sync-context session-ctx)
(def path (session-path-of session-ctx))
(assert (has? (ok (open-session-context path :dirs dirs) {:op "view"}) "kept [in_progress]"))
(native/append path (string (json-encode {:type "message" :id "feedf00d" :parentId (session-leaf-id (read-session path))
                                          :timestamp "2026-12-01T00:00:00.000Z"
                                          :message {:role "toolResult" :toolCallId "c" :toolName "todo" :isError false
                                                    :content [{:type "text" :text "..."}] :timestamp 1
                                                    :details {:op "done" :storage "session"
                                                              :phases [{:name "Tasks" :tasks [{:content "kept" :status "completed"}]}]}}})
                            "\n"))
(assert (has? (ok (open-session-context path :dirs dirs) {:op "view"}) "    - [X] kept") "OMP's own todo results restore the list")

# ---------------------------------------------------------------------------- ask (pure)

(defn question [key text &named kind choices recommended cards]
  {:key key :text text :kind kind :choices choices :recommended recommended :cards cards})
(defn choice [value &opt label] {:value value :label label})
(def form-html
  ``<form>
  <p>Sessions live in memory &amp; are lost on restart.</p>
  <fieldset>
    <legend>Session store</legend>
    <label><input type="radio" name="store" value="sqlite" checked> SQLite: one file</label>
    <label><input type="radio" name="store" value="redis"> Redis</label>
  </fieldset>
  <p>Which languages?</p>
  <label><input type="checkbox" name="langs" value="janet" checked> Janet</label>
  <label><input type="checkbox" name="langs" value="odin"> Odin</label>
  <label><input type="checkbox" name="agree"> I agree</label>
  <label>Session lifetime (days) <input type="number" name="ttl_days" value="30" min="1"></label>
  <label>Region <select name="region"><option value="eu" selected>Europe</option><option value="us">US</option></select></label>
  <label>Notes <textarea name="notes" required></textarea></label>
  <input type="hidden" name="v" value="2">
</form>``)
(var asked nil)
(defn answering [reply] (fn [questions context] (set asked [questions context]) reply))
(defn ask-text [html reply] (ask-form {:html html} (answering reply) question choice))

(def answered (ask-text form-html {:status "answered"
                                   :answers @{"store" "redis" "langs" @["odin" "zig"] "agree" true "ttl_days" "45"
                                              "region" "us" "notes" "ship it"}
                                   :notes [{:question "store" :choice "sqlite" :note "simpler\n  to run"}]}))
(def [qs context] asked)
(assert (= "Sessions live in memory & are lost on restart." context) context)
(assert (deep= (map |[($ :key) ($ :text) ($ :kind) ($ :recommended)] qs)
               @[["store" "Session store" :single "sqlite"] ["langs" "Which languages?" :multi @["janet"]]
                 ["agree" "I agree" :yes-no false] ["ttl_days" "Session lifetime (days)" :text "30"]
                 ["region" "Region" :single "eu"] ["notes" "Notes" :text nil]])
        (string/format "%q" qs))
(assert (deep= @[{:value "sqlite" :label "SQLite: one file"} {:value "redis" :label "Redis"}] ((qs 0) :choices)))
(assert (= ``User answers:
{
  "v": "2",
  "store": "redis",
  "langs": [
    "odin",
    "zig"
  ],
  "agree": "on",
  "ttl_days": 45,
  "region": "us",
  "notes": "ship it"
}
Option notes:
- Session store: SQLite: one file [store] (not chosen) — simpler
  to run`` answered) answered)
# A timeout submits the recommended answers, unless a required field is still empty.
(assert (= "No answer before the timeout; submitted the form's current values:\n{\n  \"n\": \"x\"\n}"
           (ask-text `<form><label><input type="text" name="n" value="x"></label></form>`
                     {:status "timed_out" :answers @{"n" "x"}})))
(assert (= "The ask timed out before the user answered its required fields; no answer was given."
           (ask-text form-html {:status "timed_out" :answers @{"store" "sqlite"}})))
(each [status message] [["no_user" "No user can answer here"] ["declined" "Ask tool was cancelled by the user"]
                        ["interrupted" "Ask interrupted by message"]]
  (def got (try (ask-text form-html {:status status}) ([err] (string "raised: " err))))
  (assert (string/has-prefix? (string "raised: " message) got) got))
# Decks: one native deck question; skipped cards are left out; relabeled sides are named.
(def deck-reply (ask-text ``<form><p>Which findings should I fix?</p><booldeck yes="Fix" no="Ignore">
  <card name="n_plus_one"><p>N+1 queries in /orders</p></card>
  <card name="badge"><img src="x.png" alt="Badge lags"></card><card name="third"><p>Third</p></card></booldeck></form>``
                          {:status "answered" :answers @{"__omp_deck" @[true :skip false]}}))
(assert (deep= [:deck "Which findings should I fix? (yes = Fix, no = Ignore)" @["N+1 queries in /orders" "Badge lags" "Third"]]
               [((first (asked 0)) :kind) ((first (asked 0)) :text) ((first (asked 0)) :cards)]))
(assert (= "User answers:\n{\n  \"n_plus_one\": true,\n  \"third\": false\n}" deck-reply) deck-reply)
# Forms OMP refuses to ask, with its explanations.
(assert (string/has-prefix? "Error: the <booldeck> deck cannot be asked:\n- The form also has other controls (x)."
                            (ask-text `<form><booldeck><card><p>a</p></card></booldeck><input name="x"></form>` {})))
(assert (string/has-prefix? "Error: a <fieldset> holds radios that each carry a different `name`, so each is a group of its own:\n- <fieldset> \"Pick\": a, b"
                            (ask-text `<form><fieldset><legend>Pick</legend><input type="radio" name="a" value="1"><input type="radio" name="b" value="2"></fieldset></form>` {})))
(assert (string/has-prefix? "Error: the form has no named controls." (ask-text `<form><p>hi</p></form>` {})))
# The pre-HTML questions list is asked as the form OMP rebuilds from it.
(ask-form {:questions [{:id "db" :question "Which DB?" :options [{:label "pg" :description "server"} {:label "lite"}] :recommended 1}
                           {:question "Why?"}]}
              (answering {:status "answered" :answers @{}}) question choice)
(assert (deep= (map |[($ :key) ($ :text) ($ :kind) ($ :recommended)] (asked 0))
               @[["db" "Which DB?" :single "lite"] ["q2" "Why?" :text nil]]))
(assert (= "pg — server" (get-in asked [0 0 :choices 0 :label])))

# ---------------------------------------------------------------------------- end to end

(def server (os/spawn [(os/getenv "OMP_BIN") "agent/json.janet" "tests/http-server.janet"] :p))
(def repo (string base "/repo"))
(def store (string base "/store"))
(defn git [& args]
  (def proc (os/spawn ["git" "-C" repo ;args] :p {:out :pipe :err :pipe}))
  (def out (:read (proc :out) :all))
  (def err (:read (proc :err) :all))
  (assert (zero? (os/proc-wait proc)) (string/join [;args (string (or err ""))] " "))
  (string/trim (string (or out ""))))
(defer (do (os/proc-kill server) (os/proc-wait server) (remove-tree base))
  (var ready false)
  (for attempt 0 200
    (unless ready
      (set ready (= 200 ((http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)))
      (unless ready (os/sleep 0.025))))
  (assert ready "fixture server did not start")
  (os/mkdir repo)
  (git "init" "-q" "-b" "main")
  (each [k v] [["GIT_AUTHOR_NAME" "Omp Test"] ["GIT_COMMITTER_NAME" "Omp Test"]
               ["GIT_AUTHOR_EMAIL" "omp@example.invalid"] ["GIT_COMMITTER_EMAIL" "omp@example.invalid"]]
    (os/setenv k v))
  (spit (string repo "/a.txt") "one\n")
  (git "add" "-A")
  (git "update-ref" "refs/heads/main" (git "commit-tree" (git "write-tree") "-m" "initial"))
  # A user agent and a project agent shadowing a bundled one.
  (os/setenv "PI_CODING_AGENT_DIR" (string base "/agent-dir"))
  (os/mkdir (string base "/agent-dir"))
  (os/mkdir (string base "/agent-dir/agents"))
  (spit (string base "/agent-dir/agents/helper.md") "---\nname: helper\ndescription: Helps\ntools: read, grep\n---\nYou help.")
  (os/mkdir (string repo "/.omp"))
  (os/mkdir (string repo "/.omp/agents"))
  (spit (string repo "/.omp/agents/sonic.md") "---\nname: sonic\ndescription: Project sonic\n---\nFast.")
  (def agents (discover-agents repo))
  (assert (deep= @["helper" "reviewer" "scout" "security-reviewer" "sonic" "task"] (map |($ :name) agents)))
  (def by-name (tabseq [a :in agents] (a :name) a))
  (assert (= "project" (get-in by-name ["sonic" :source])))
  (assert (= "user" (get-in by-name ["helper" :source])))
  (assert (deep= @["read" "find" "grep" "glob" "ast_grep" "web_search"] (get-in by-name ["scout" :tools])))
  (assert (get-in by-name ["scout" :output :properties :summary]) "scout's output schema")
  (assert (has? (get-in by-name ["task" :system-prompt]) "Worker agent: delegated tasks."))

  (def registry (standard-registry))
  (define-provider registry {:id :script :protocol :openai-chat :endpoint (string origin "/script")
                             :credential "OMP_TEST_KEY"})
  (defn agent [&opt config]
    (open-agent (merge {:registry registry :provider :script :model "m" :root repo :access :shell :steps 6
                        :worktrees store :worktree-session "t1"} (or config {}))))
  (defn run [config prompt]
    (def a (agent config))
    (defer ((a :close))
      (def result ((a :run) prompt))
      [a (result :status) (text-of (get-in result [:message :content]))]))
  (defn call [tool args] (string "CALL:" tool " " (json-encode args)))
  # The wait tool's text; a wait that delivered nothing is flagged useless (OMP's idle poll).
  (defn wait-text [tools]
    (def r (((tools "wait") :run) {}))
    (assert (= (r :useless) (or (= wait-nothing (text-of (r :content))) nil)) (string/format "%q" r))
    (text-of (r :content)))
  # The synchronous task tool (:task-async false): results come back in the call.
  (def sync {:task-async false})

  # todo as a model tool and as the cell function, on the same session list.
  (def [todo-agent _ todo-said] (run nil (call "todo" {:op "init" :list [{:phase "Do" :items ["first" "second"]}]})))
  (assert (has? todo-said "saw: Remaining items (2):\n  - first [in_progress] (Do)") todo-said)
  (assert (= "first" (get-in (todo-phases-of ((todo-agent :context) :todos)) [0 :tasks 0 :content])))
  (def [_ _ snippet-said] (run nil `RUN:(do (todo "init" :items ["x"]) (todo "done" :task "x") (todo-phases))`))
  (assert (has? snippet-said `:status "completed"`) snippet-said)
  (def [_ _ bad-todo] (run nil (call "todo" {:op "done" :task "nope"})))
  (assert (has? bad-todo "saw: Errors: Task \"nope\" not found; The todo list is empty") bad-todo)

  # ask: offered only when someone can answer; through a daemon (`serve`, where questions
  # reach the client, as tests/questions.janet does) the form is asked natively and the
  # client's answer comes back as OMP's result text.
  (assert (nil? (get-in (agent) [:agent :tools "ask"])) "no ask tool without anyone to ask")
  (assert (get-in (agent {:ask (fn [_ _] nil)}) [:agent :tools "ask"]) "a client answers")
  (def data (string base "/data"))
  (os/mkdir data)
  (write-models-yml data origin {"script" "/script"})
  (def socket (string data "/d.sock"))
  (def daemon (os/spawn [(os/getenv "OMP_BIN") "serve" "--socket" socket] :pe
                        {"OMP_ROOT" (os/cwd) "OMP_DATA" data "OMP_TEST_KEY" "test-secret" "HOME" data
                         "OMP_CREDENTIAL_BINDINGS" (string "OMP_TEST_KEY=" origin) "PATH" (os/getenv "PATH")
                         :err :pipe}))
  (defer (do (os/proc-kill daemon) (os/proc-wait daemon))
    (var up false)
    (for attempt 0 400 (unless up (set up (truthy? (os/stat socket))) (unless up (os/sleep 0.025))))
    (assert up "daemon did not start")
    (def seen @[])
    (daemon-request socket {:type "prompt" :session "a" :cwd repo :provider "script" :model "m" :access "write"
                            :text (call "ask" {:html `<form><p>Pick a store.</p><fieldset><legend>Store</legend><label><input type="radio" name="store" value="sqlite" checked> SQLite</label><label><input type="radio" name="store" value="redis"> Redis</label></fieldset><label><input type="checkbox" name="cache" value="yes"> Cache</label></form>`})}
                    (fn [m]
                      (array/push seen m)
                      (when (= "question" (m :type))
                        ((m :send) {:type "answer" :id (m :id) :answer "redis" :more [["no"]]
                                    :notes [{:item 0 :choice "sqlite" :note "maybe later"}]}))))
    (def q (find |(= "question" ($ :type)) seen))
    (assert (and q (= "Pick a store." (q :context)) (deep= @["single" "yes_no"] (map |($ :kind) (q :items)))
                 (deep= @["sqlite"] (get-in q [:items 0 :default])))
            (string/format "%q" seen))
    (def ask-said (string/join (keep |(when (= "text" ($ :type)) ($ :delta)) seen)))
    (assert (= "saw: User answers:\n{\n  \"store\": \"redis\"\n}\nOption notes:\n- Store: SQLite [store] (not chosen) — maybe later" ask-said) ask-said))

  # task: subagents with roles, in order; a structured agent yields its data; a read-only
  # agent cannot write; an unknown agent is refused; the result blocks are OMP's.
  (def [_ _ said] (run sync (call "task" {:context "# Goal\nTest."
                                          :tasks [{:name "Adder" :task "RUN:(+ 1 2)" :solutionSpace "one fix"}
                                                  {:agent "scout" :task (call "yield" {:data {:summary "found"}}) :solutionSpace "open"}
                                                  {:agent "scout" :task `RUN:(fs-write "made.txt" "x")` :solutionSpace "none"}
                                                  {:agent "nobody" :task "x" :solutionSpace "none"}]})))
  (def blocks (string/split "\n\n<task-result" said))
  (assert (= 4 (length blocks)) said)
  (assert (peg/match ~(* "saw: <task-result id=\"Adder\" agent=\"task\" status=\"completed\" model=\"m\" duration=\"" (thru "\">\n<output>\nsaw: 3\n</output>\n</task-result>") -1) (blocks 0)) (blocks 0))
  (assert (has? (blocks 1) ` id="Scout1" agent="scout" status="completed"`) (blocks 1))
  (assert (has? (blocks 1) "<output>\n{\"summary\":\"found\"}\n</output>") (blocks 1))
  (assert (has? (blocks 2) "may not write") (blocks 2))
  (assert (nil? (os/stat (string repo "/made.txt"))) "a read-only agent wrote nothing")
  (assert (has? (blocks 3) `status="failed (exit 1)"`) (blocks 3))
  (assert (has? (blocks 3) `Unknown agent "nobody"`) (blocks 3))
  # A child runs under its soft request budget (task.softRequestBudget), not its parent's
  # limits: one that keeps working is stopped at 1.5x it.
  (def [_ _ looped] (run (merge sync {:settings {"task.softRequestBudget" 2}})
                         (call "task" {:context "" :tasks [{:name "Looper" :task "STEPS:50" :solutionSpace "x"}]})))
  (assert (has? looped `status="failed (exit 1)"`) looped)
  (assert (has? looped "Soft request budget exceeded (3 requests; budget 2)") looped)

  # Depth: a child has no task tool, and its cells cannot spawn task agents either.
  (def [_ _ deep] (run sync (call "task" {:context "" :tasks [{:name "Kid" :task (call "task" {:context "" :tasks []}) :solutionSpace "x"}]})))
  (assert (has? deep "<output>\nsaw: unknown tool task\n</output>") deep)
  (def [_ _ deep-snippet] (run sync (call "task" {:context "" :tasks [{:name "Kid" :task `RUN:(tool/task :context "" :tasks [{:task "x" :solutionSpace "y"}])` :solutionSpace "x"}]})))
  (assert (has? deep-snippet "may not spawn further subagents") deep-snippet)
  (assert (nil? (get-in (agent {:task-depth 0}) [:agent :tools "task"])) "task-depth 0 disables task")
  (assert (nil? (get-in (agent {:task-depth 0}) [:agent :tools "wait"])) "no wait without background tasks")
  (assert (nil? (get-in (agent sync) [:agent :tools "wait"])) "no wait for the synchronous task tool")

  # isolated: the child works in its own worktree; its completed change is applied home.
  (def [_ _ iso] (run sync (call "task" {:context "" :tasks [{:name "Iso" :isolated true :solutionSpace "x"
                                                             :task `RUN:(do (fs-write "a.txt" "one\nfrom iso\n") (os/cwd))`}]})))
  (assert (has? iso `status="completed"`) iso)
  (assert (has? iso "<merge-summary>\nIsolation: applied the agent's changes to your checkout (a.txt).\n</merge-summary>") iso)
  (assert (= "one\nfrom iso\n" (string (slurp (string repo "/a.txt")))) "the change came home")
  (assert (empty? (json-decode (or ((eval-in-session ((agent) :session) `(json-encode (job-list :kind "worktree"))`) :value) "[]")))
          "an applied worktree is removed")

  # Background tasks (OMP's async task): the call returns the spawn feedback at once; the
  # turn the model ends is held open until the result arrives as OMP's async-result notice.
  (def async-agent (agent))
  (assert (has? (get-in async-agent [:agent :tools "task" :description]) "IDs return immediately") "the async task.md")
  (assert (has? (get-in async-agent [:agent :tools "task" :description]) "- `wake`: `\"each\"` (default)"))
  ((async-agent :close))
  (def [held status held-said] (run nil (call "task" {:context "" :tasks [{:name "Adder" :task "RUN:(+ 1 2)" :solutionSpace "x"}]})))
  (assert (= :complete status))
  (assert (peg/match ~(* "echo: <system-notice>\nBackground job Adder has completed.\nResume your work using the result below.\n"
                         "<task-result id=\"Adder\" agent=\"task\" status=\"completed\" model=\"m\" duration=\""
                         (thru "\">\n<output>\nsaw: 3\n</output>\n</task-result>\n</system-notice>") -1)
                     held-said) held-said)
  (def seen-texts (map |(text-of ($ :content)) (visible-messages (held :context))))
  (assert (find |(= "Spawned agent `Adder` (job `Adder`)." $) seen-texts) (string/format "%q" seen-texts))
  (assert (find |(= "saw: Spawned agent `Adder` (job `Adder`)." $) seen-texts) "the model went on before the result came")

  # Results that landed meanwhile join at the next model request.
  (def early (agent))
  (defer ((early :close))
    (def early-tool (get-in early [:agent :tools "task"]))
    (assert (= "Spawned agent `Early` (job `Early`)." ((early-tool :run) {:context "" :tasks @[{:name "Early" :task "RUN:(+ 2 2)" :solutionSpace "x"}]})))
    (assert (jobs-await (early :jobs) nil (+ (os/clock :monotonic) 30)))
    (def r ((early :run) "hello"))
    (def texts (map |(text-of ($ :content)) (visible-messages (early :context))))
    (def at-hello (find-index |(and (string? $) (string/has-suffix? "hello" $)) texts))
    (assert (string/has-prefix? "<system-notice>\nBackground job Early has completed." (texts (+ 1 at-hello))) (string/format "%q" texts))
    (assert (string/has-prefix? "echo: <system-notice>" (text-of (get-in r [:message :content]))))
    # A second call naming the same child gets a fresh job id.
    (assert (= "Spawned agent `Early` (job `Early-2`)." ((early-tool :run) {:context "" :tasks @[{:name "Early" :task "RUN:1" :solutionSpace "x"}]}))))

  # wait: blocks until a job settles, reports it and what still runs; then the rest; then nothing.
  (def waiter (agent))
  (defer ((waiter :close))
    (def tools (get-in waiter [:agent :tools]))
    (assert (= wait-nothing (wait-text tools)))
    (def spawned (((tools "task") :run) {:context "" :tasks @[{:name "Fast" :task "RUN:(+ 1 2)" :solutionSpace "x"}
                                                            {:name "Slow" :task `RUN:(bash "sleep 4")` :solutionSpace "x"}]}))
    (assert (= "Spawned 2 background agents using task.\n- `Fast` (job `Fast`)\n- `Slow` (job `Slow`)" spawned) spawned)
    (def first-wait (wait-text tools))
    (assert (peg/match ~(* "## Completed (1)\n\n### Fast [task] — completed\nLabel: Fast\n```\n<task-result id=\"Fast\""
                           (thru "saw: 3\n</output>\n</task-result>\n```\n\n## Still Running (1)\n\n- `Slow` [task] — Slow") -1)
                       first-wait) first-wait)
    (def second-wait (wait-text tools))
    (assert (string/has-prefix? "## Completed (1)\n\n### Slow [task] — completed" second-wait) second-wait)
    (assert (= wait-nothing (wait-text tools)))
    # wake "all": a finished sibling waits for its wave; the wave is delivered whole.
    (def wave (((tools "task") :run) {:context "" :wake "all"
                                      :tasks @[{:name "Quick" :task "RUN:1" :solutionSpace "x"}
                                              {:name "Later" :task `RUN:(bash "sleep 1")` :solutionSpace "x"}]}))
    (assert (has? wave "2 of them share one wave (`wake: \"all\"`)") wave)
    (def together (wait-text tools))
    (assert (string/has-prefix? "## Completed (2)" together) together)
    (assert (not (has? together "Still Running")) together)
    # Refusals: one bad task of two is reported; all bad fails the call.
    (def mixed (((tools "task") :run) {:context "" :tasks @[{:name "Ok" :task "RUN:1" :solutionSpace "x"}
                                                         {:agent "nobody" :task "x" :solutionSpace "x"}]}))
    (assert (string/has-prefix? "Spawned 1 background agent using task. Failed to schedule 1 spawn: Nobody1: Unknown agent \"nobody\"" mixed) mixed)
    (assert (has? mixed "\n- `Ok` (job `Ok`)") mixed)
    (def none (((tools "task") :run) {:context "" :tasks @[{:agent "nobody" :task "x" :solutionSpace "x"}]}))
    (assert (string/has-prefix? "Failed to start background task job: Nobody1: Unknown agent" none) none)
    # Isolated in the background: the worktree travels with the job and its change comes
    # home when the result is delivered; a refused isolated task's worktree is removed.
    (def worktrees |(json-decode (or ((eval-in-session (waiter :session) `(json-encode (job-list :kind "worktree"))`) :value) "[]")))
    (def refused (((tools "task") :run) {:context "" :tasks @[{:agent "nobody" :isolated true :task "x" :solutionSpace "x"}]}))
    (assert (has? refused "Unknown agent") refused)
    (assert (empty? (worktrees)) "a refused task's worktree is removed")
    (assert (= "Spawned agent `IsoBg` (job `IsoBg`)."
               (((tools "task") :run) {:context "" :tasks @[{:name "IsoBg" :isolated true :solutionSpace "x"
                                                            :task `RUN:(fs-write "bg.txt" "from the background\n")`}]})))
    (def iso-wait (wait-text tools))
    (assert (has? iso-wait "Isolation: applied the agent's changes to your checkout (bg.txt).") iso-wait)
    (assert (= "from the background\n" (string (slurp (string repo "/bg.txt")))) "the change came home")
    (assert (empty? (worktrees)) "an applied worktree is removed")
    (os/rm (string repo "/bg.txt")))

  # One job registry (OMP's job manager): a cell's bash jobs and task jobs share the wait
  # tool, its report and the async-result notice; a bash job holds no turn and outlives it.
  (def jobber (agent))
  (defer ((jobber :close))
    (def tools (get-in jobber [:agent :tools]))
    (defn cell [code] (def r (eval-in-session (jobber :session) code)) (assert (r :ok) (string/format "%q" r)) (r :value))
    (assert (= "bash-1" (cell `((bash "sleep 1; echo built" :background true) :job)`)))
    (assert (= "Spawned agent `Fast` (job `Fast`)." (((tools "task") :run) {:context "" :tasks @[{:name "Fast" :task "RUN:(+ 1 2)" :solutionSpace "x"}]})))
    (def listed (cell `(string/format "%j" (map |[($ :job) ($ :kind) ($ :label)] (job-list)))`))
    (assert (= `@[("bash-1" :bash "sleep 1; echo built") ("Fast" :task "Fast")]` listed) listed)
    (def both (wait-text tools))
    (assert (string/has-prefix? "## Completed (2)" both) both)
    (assert (has? both "### Fast [task] — completed\nLabel: Fast\n```\n<task-result id=\"Fast\"") both)
    (assert (has? both "### bash-1 [bash] — completed\nLabel: sleep 1; echo built\n```\nbuilt\n```") both)
    (assert (not (has? both "Still Running")) both)
    # A running bash job is listed as still running beside a delivered task; a failed one
    # reports its exit code.
    (cell `(def server (bash "sleep 30" :background true))`)
    (cell `(bash "echo oops; exit 2" :background true)`)
    (((tools "task") :run) {:context "" :tasks @[{:name "Quick" :task "RUN:1" :solutionSpace "x"}]})
    (def some (wait-text tools))
    (assert (has? some "### bash-3 [bash] — failed\nLabel: echo oops; exit 2\n```\noops\n\n[exit code 2]\n```") some)
    (assert (has? some "### Quick [task] — completed") some)
    (assert (has? some "## Still Running (1)\n\n- `bash-2` [bash] — sleep 30") some)
    # The notice path: a bash job that ended between requests joins the next one; the
    # running server does not hold the turn, and outlives it.
    (cell `(bash "echo hi" :background true)`)
    (assert (jobs-await (jobber :jobs) nil (+ (os/clock :monotonic) 30)))
    (def began (os/clock :monotonic))
    (def r ((jobber :run) "hello"))
    (assert (< (- (os/clock :monotonic) began) 10) "a running bash job holds no turn")
    (assert (string/has-prefix? "echo: <system-notice>\nBackground job bash-4 has completed.\nResume your work using the result below.\nhi\n</system-notice>"
                                (text-of (get-in r [:message :content]))) (string/format "%q" r))
    (assert (= "running" (cell `((job-status server) :status)`)) "the bash job outlived the turn")
    (assert (= "true" (cell `(job-cancel server)`)))
    (assert (= wait-nothing (wait-text tools)) "a job the cell cancelled is delivered"))

  # wait collects completions that land close together (OMP's settle window): a model that
  # spawns two children, waits once and answers makes three requests; the later child's
  # result never re-opens the answered turn (the bench's subagents scenario). Both children
  # hold until the model calls wait; then one finishes at once and the other 0.3 s later.
  (def settler (agent))
  (defer ((settler :close))
    (def gate (string base "/settle-gate"))
    (defn gated [extra] (string `RUN:(bash "for i in $(seq 600); do [ -f ` gate ` ] && break; sleep 0.05; done` extra `")`))
    (def requests @[])
    (defn reply [stop & content] {:role :assistant :content content :stop stop :usage (usage)})
    (put (settler :agent) :call
         (fn [request on-event]
           (array/push requests request)
           (case (length (filter |(= :tool-result ($ :role)) (request :messages)))
             0 (reply :tool-use {:type :tool-call :id "t1" :name "task"
                                 :arguments {:context "" :tasks @[{:name "Soon" :task (gated "") :solutionSpace "x"}
                                                                  {:name "Later" :task (gated "; sleep 0.3") :solutionSpace "x"}]}})
             1 (do (spit gate "") (reply :tool-use {:type :tool-call :id "t2" :name "wait" :arguments {}}))
             (reply :stop {:type :text :text "both done"}))))
    (def r ((settler :run) "spawn and wait"))
    (assert (= :complete (r :status)) (string/format "%q" r))
    (def waited (text-of ((last (filter |(= :tool-result ($ :role)) (visible-messages (settler :context)))) :content)))
    (assert (string/has-prefix? "## Completed (2)" waited) waited)
    (assert (not (has? waited "Still Running")) waited)
    (assert (= 3 (length requests)) (string/format "%d model requests: %q" (length requests)
                                                   (map |(text-of ($ :content)) (visible-messages (settler :context))))))

  # Cancelling the parent's turn cancels its children: the turn ends at once, the child's
  # session is gone and its worktree removed.
  (def parent (agent))
  (defer ((parent :close))
    (ev/spawn (ev/sleep 1.5) ((parent :cancel)))
    (def began (os/clock :monotonic))
    (def r ((parent :run) (call "task" {:context "" :tasks @[{:name "Sleeper" :isolated true :solutionSpace "x"
                                                               :task `RUN:(bash "sleep 30")`}]})))
    (assert (= :aborted (r :status)) (string/format "%q" r))
    (assert (< (- (os/clock :monotonic) began) 15) "the cancel ended the turn and its child")
    (assert (empty? ((parent :jobs) :jobs)) "the turn's jobs were reaped")
    (assert (= 1 (length (keys (get-in parent [:agent :cancel :sessions])))) "only the parent's session is left")
    (assert (empty? (get-in parent [:agent :cancel :children])) "no child cancel is left")
    (def listed (eval-in-session (parent :session) `(json-encode (job-list :kind "worktree"))`))
    (assert (empty? (json-decode (or (listed :value) "[]"))) (string/format "the child's worktree was removed: %q" listed)))
  (print "OMP todo, ask and task fixtures passed"))
