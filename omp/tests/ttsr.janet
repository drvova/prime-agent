# Time-traveling stream rules (agent/ttsr.janet) driving agent-turn with a scripted,
# streaming model: a match aborts the request, drops the partial reply, injects the
# rule as a hidden <system-interrupt> and asks again.
(def root (string (or (os/getenv "TMPDIR") "/tmp") "/omp-ttsr-" (os/time) "-"
                  (math/floor (* 1e9 (math/random)))))
(defn remove-tree [p]
  (when (= :directory (os/lstat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/lstat p) (os/rm p)))
(defn has? [text part] (truthy? (string/find part text)))

# Globs as rule globs and tool scopes use them.
(assert (glob-match? "*.ts" "src/a.ts") "a pattern without a slash matches the base name")
(assert (glob-match? "src/**/*.ts" "src/a/b/c.ts"))
(assert (glob-match? "src/**/*.ts" "src/c.ts"))
(assert (not (glob-match? "src/*.ts" "src/a/c.ts")))
(assert (glob-match? "*.{ts,tsx}" "x.tsx"))
(assert (glob-match? "file?.[a-c]" "file1.b"))
(assert (not (glob-match? "file?.[!a-c]" "file1.b")))

# The native regex the conditions run on.
(assert (deep= @[2 13] (native/regex-find "console\\.log" "x console.log(1)")))
(assert (deep= @[2 5] (native/regex-find "(?:foo|bar)\\b" "a FOO" "i")))
(assert (nil? (native/regex-find "zz" "abc")))
(assert (fails? |(native/regex-find "(" "abc")))

# A scripted model: each reply is a list of stream events and a final message. on-event
# answering :cancel stops the stream there, as provider-call does: the reply is aborted
# with what streamed so far.
(defn streaming [replies requests]
  (fn [request on-event]
    (array/push requests request)
    (def [events final] (replies (- (length requests) 1)))
    (var cancelled false)
    (def text @"")
    (each e events
      (when (= :text (e :type)) (buffer/push text (e :delta)))
      (when (and on-event (= :cancel (on-event e))) (set cancelled true) (break)))
    (if cancelled
      {:role :assistant :content [{:type :text :text (string text)}] :stop :aborted
       :usage (usage :input 5 :output 1) :failure {:kind :cancelled :message "cancelled" :retryable false}}
      final)))
(defn text-reply [& deltas]
  [(map |{:type :text :delta $} deltas)
   {:role :assistant :content [{:type :text :text (string ;deltas)}] :stop :stop :usage (usage :input 5 :output 2)}])
(defn tool-reply [id name & arg-deltas]
  [[{:type :tool-call :block 0 :id id :name name} ;(map |{:type :tool-call :block 0 :delta $} arg-deltas)]
   {:role :assistant :content [{:type :tool-call :id id :name name :arguments (json-decode (string ;arg-deltas))}]
    :stop :tool-use :usage (usage :input 5 :output 2)}])

(def saved-home (os/getenv "HOME"))
(def saved-agent (os/getenv "PI_CODING_AGENT_DIR"))
(defer (do (remove-tree root) (os/setenv "HOME" saved-home) (os/setenv "PI_CODING_AGENT_DIR" saved-agent))
  (os/mkdir root)
  (each d ["home" "agent" "agent/rules" "work" "work/.git"] (os/mkdir (string root "/" d)))
  (os/setenv "HOME" (string root "/home"))
  (os/setenv "PI_CODING_AGENT_DIR" (string root "/agent"))
  (defn rule-file [name text] (spit (string root "/agent/rules/" name) text))
  (rule-file "no-console.md" "---\ncondition: console\\.log\ndescription: No console\n---\nUse the project logger, never console.log.")
  (rule-file "todo-ts.md" "---\nttsr_trigger: [\"TODO\", \"FIXME\"]\nscope: tool:edit(*.ts)\nrepeatMode: always\n---\nResolve TODOs instead of adding them.")
  (rule-file "secrets.mdc" "---\ncondition: (?i)password\nscope: thinking\n---\nNever think about passwords.")
  (rule-file "quiet.md" "---\ncondition: shout\ninterruptMode: never\n---\nNo shouting.")
  (rule-file "broken.md" "---\ncondition: \"(unclosed\"\ndescription: Broken condition\n---\nFalls back to the rulebook.")
  (rule-file "nowhere.md" "---\ncondition: x\nscope: nowhere()\n---\nUnreachable scope.")

  (def inputs (discover-prompt-inputs (string root "/work")))
  (def buckets (bucket-rules (inputs :rules)))
  (assert (deep= @["no-console" "quiet" "secrets" "todo-ts"] (sort (map |(get-in $ [:rule :name]) (buckets :ttsr)))))
  (assert (deep= @["broken"] (map |($ :name) (buckets :rulebook))) "an invalid condition leaves an ordinary rule")
  (assert (= 1 (length (filter |(has? $ "invalid condition") (buckets :warnings)))))
  (def todo-entry (find |(= "todo-ts" (get-in $ [:rule :name])) (buckets :ttsr)))
  (assert (deep= ["TODO" "FIXME"] (tuple ;(map first (todo-entry :conditions)))))

  (def edits @[])
  (def tools @{})
  (define-tool tools {:name "edit" :description "Edit a file"
                      :params [[:path :string true] [:new :string true]]
                      :run (fn [args] (array/push edits (args :path)) "edited")})
  (defn new-agent [watcher replies requests]
    @{:context (new-context) :model "m" :budget 6 :tools tools
      :hooks {:model-request [(ttsr-hook watcher)]} :call (streaming replies requests)})

  # 1. A text match aborts, discards the partial reply, injects the rule and retries.
  (def watcher (new-ttsr-watcher (buckets :ttsr)))
  (def requests @[])
  (def agent (new-agent watcher @[(text-reply "Debug with " "console" ".log(x) and " "more")
                                  (text-reply "Use the logger.")
                                  (text-reply "Again console.log(y)")]
                        requests))
  (def seen @[])
  (def outcome (agent-turn agent "add logging" :on-event |(array/push seen $)))
  (assert (= :complete (outcome :status)))
  (assert (= 2 (outcome :steps)) "the interrupted request counts as a step")
  (assert (= "Use the logger." (get-in outcome [:message :content 0 :text])))
  (assert (deep= @["Debug with " "console" ".log(x) and " "Use the logger."] (seq [e :in seen :when (= :text (e :type))] (e :delta)))
          "the stream stops at the delta that matched")
  (assert (deep= [{:type :ttsr :rules @["no-console"]}] (tuple ;(filter |(= :ttsr ($ :type)) seen))))
  (def retry (requests 1))
  (assert (= 2 (length (retry :messages))) "the partial reply is not sent again")
  (def interrupt (get-in retry [:messages 1 :content 0 :text]))
  (assert (= :user (get-in retry [:messages 1 :role])))
  (assert (string/has-prefix? (string "<system-interrupt reason=\"rule_violation\" rule=\"no-console\" path=\""
                                      root "/agent/rules/no-console.md\">\n") interrupt))
  (assert (has? interrupt "Matched: \"Debug with console.log(x) and\"\n"))
  (assert (string/has-suffix? "MUST comply:\n\nUse the project logger, never console.log.\n</system-interrupt>" interrupt))
  (def history (map |($ :message) ((agent :context) :history)))
  (assert (deep= @[:user :user :assistant] (map |($ :role) history)) "user prompt, hidden interrupt, final reply")
  (assert (deep= {:ttsr @["no-console"] :hidden true} (get-in (agent :context) [:history 1 :meta])))
  (assert (deep= @["user" "text"] (map |($ :kind) ((history-summary (agent :context)) :rows)))
          "the interrupt is not part of the transcript a client shows")
  (model-request retry)

  # 2. repeatMode once: the rule does not fire again in this session.
  (def second (agent-turn agent "and now?"))
  (assert (= :complete (second :status)))
  (assert (= 1 (second :steps)))
  (assert (= "Again console.log(y)" (get-in second [:message :content 0 :text])))

  # ttsr-restore: a session reopened from its history keeps fired rules fired.
  (def restored (ttsr-restore (new-ttsr-watcher (buckets :ttsr)) (agent :context)))
  (def r-requests @[])
  (def r-agent (new-agent restored @[(text-reply "console.log again")] r-requests))
  (assert (= 1 ((agent-turn r-agent "go") :steps)))

  # 3. Tool scope with a path glob: only edits of *.ts files; repeatMode always fires again
  #    on a later request but never on the retry its reminder started.
  (def t-watcher (new-ttsr-watcher (buckets :ttsr)))
  (def t-requests @[])
  (def t-agent (new-agent t-watcher
                          @[(tool-reply "c1" "edit" `{"path":"notes.md",` `"new":"TODO later"}`)
                            (tool-reply "c2" "edit" `{"path":"src/a.ts",` `"new":"// TO` `DO fix"}`)
                            (tool-reply "c3" "edit" `{"path":"src/a.ts","new":"// TODO again"}`)
                            (text-reply "done")]
                          t-requests))
  (def t-outcome (agent-turn t-agent "edit things"))
  (assert (= :complete (t-outcome :status)))
  (assert (deep= @["notes.md" "src/a.ts"] edits) "the interrupted edit never ran; the retry's did")
  (assert (= 4 (length t-requests)))
  (assert (has? (get-in (last (get-in t-requests [2 :messages])) [:content 0 :text]) "rule=\"todo-ts\""))
  (assert (deep= @[:user :assistant :tool-result :user :assistant :tool-result :assistant]
                 (map |(get-in $ [:message :role]) ((t-agent :context) :history))))
  # A later request: the always rule may fire again.
  (array/clear edits)
  (def t2-requests @[])
  (def t2-agent (new-agent t-watcher @[(tool-reply "c4" "edit" `{"path":"b.ts","new":"FIXME"}`) (text-reply "ok")] t2-requests))
  (put t2-agent :context (t-agent :context))
  (agent-turn t2-agent "more")
  (assert (empty? edits) "the always rule interrupted again")

  # 4. Thinking scope with an inline (?i) flag; interruptMode never does not interrupt.
  (def k-requests @[])
  (def k-agent (new-agent (new-ttsr-watcher (buckets :ttsr))
                          @[[[{:type :thinking :delta "the PassWord is"} {:type :text :delta "hi"}]
                             {:role :assistant :content [{:type :text :text "hi"}] :stop :stop :usage (usage)}]
                            (text-reply "I will SHOUT shout")]
                          k-requests))
  (def k-outcome (agent-turn k-agent "think"))
  (assert (= 2 (k-outcome :steps)))
  (assert (has? (get-in (k-requests 1) [:messages 1 :content 0 :text]) "rule=\"secrets\""))
  (assert (= "I will SHOUT shout" (get-in k-outcome [:message :content 0 :text])))

  # 5. The hook composes with the runtime's cell hooks; the user's own cancel still wins.
  (def runtime (new-runtime (new-provider-registry)))
  (def outer @[])
  (declare-cell runtime {:id :observer :start (fn [scope _] (around scope :model-request
                                                                    (fn [next request on-event]
                                                                      (array/push outer (length (request :messages)))
                                                                      (next request on-event))))})
  (assert (nil? ((start-cell runtime :observer) :error)))
  (def c-requests @[])
  (def c-agent (new-agent (new-ttsr-watcher (buckets :ttsr)) @[(text-reply "a console.log") (text-reply "b")] c-requests))
  (put c-agent :runtime runtime)
  (assert (= :complete ((agent-turn c-agent "go") :status)))
  (assert (deep= @[1 2] outer) "runtime hooks see the retry with the injected message")
  (def u-agent (new-agent (new-ttsr-watcher (buckets :ttsr)) @[(text-reply "stop " "here")] @[]))
  (def u-outcome (agent-turn u-agent "go" :on-event (fn [e] (when (= :text (e :type)) :cancel))))
  (assert (= :aborted (u-outcome :status)) "a cancel from on-event is not a rule match"))
(print "TTSR fixtures passed")
