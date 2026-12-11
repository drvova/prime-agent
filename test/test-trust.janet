(use ./harness)
(import ../src/dsl :as dsl)
(import ../src/kernel/policy :as policy)
(import ../src/kernel/call_classes :as classes)
(import ../src/engine/session :as engine-session)
(import ../src/runtime/runtime :as runtime)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-trust-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(os/mkdir (string tmp "/work"))
(spit (string tmp "/work/note.txt") "inside\n")
(spit (string tmp "/secret.txt") "outside\n")
(os/symlink (string tmp "/secret.txt") (string tmp "/work/link.txt"))

(array/insert module/paths 0 [":all:.janet" :source |(string/has-prefix? "/" $)])

(deftest every-bound-kernel-function-has-exactly-one-class
  # The guard: a default tool module that binds a function the table does
  # not list fails here, and so does a listed name no module binds.
  (def mods [;engine-session/default-tool-modules
             (string (string/slice (first engine-session/default-tool-modules) 0 -6) "/kernel/scheduler")])
  (def bound (sorted (distinct (mapcat |(map (fn [t] (t :name)) (dsl/tools-in (require $))) mods))))
  (is= bound (sorted (filter |(not (index-of $ ["session-info step-budget" "web-read save" "session-info usage" "session-info reload"])) (keys classes/classes))))
  (is= :privileged (classes/class-of "server/tool" :exec))
  (is= :kernel (classes/class-of "my-pure-helper" :pure)))

(defn call [tool & args] {:tool tool :effect :exec :args args
                          :call (string "(" tool (string/join (map |(string/format " %j" $) args)) ")")})

(deftest an-untrusted-turn-is-admitted-the-local-set-under-its-directory
  (def p (policy/policy-fn {:trust :untrusted :cwd (string tmp "/work")}))
  (is= true (p (call "fs-read" "note.txt")))
  (is= true (p (call "fs-grep" "x" :dir ".")))
  (is= true (p (call "fs-find" "src/**/*.janet")))
  (is= true (p (call "todo")))
  (is= true (p (call "end-turn")))
  (is= true (p (call "output-read" "out:1")))
  (is= true (p (call "job-wait" "cell-1")))
  # Paths that climb or link out, a glob that climbs, and everything privileged.
  (is= `refused for an untrusted turn: (fs-read "../secret.txt")` (p (call "fs-read" "../secret.txt")))
  (is= `refused for an untrusted turn: (fs-read "link.txt")` (p (call "fs-read" "link.txt")))
  (is= `refused for an untrusted turn: (fs-read "/etc/passwd")` (p (call "fs-read" "/etc/passwd")))
  (is= `refused for an untrusted turn: (fs-grep "x" :dir "/")` (p (call "fs-grep" "x" :dir "/")))
  (is= `refused for an untrusted turn: (fs-find "../**")` (p (call "fs-find" "../**")))
  (each tool ["bash" "fs-write" "web-read" "web-search" "harness-get" "history-read" "rlm-spawn"
              "agent-send" "context-edit" "mcp-call" "server/tool" "session-info step-budget" "session-info usage"]
    (is= (string "refused for an untrusted turn: (" tool ")") (p (call tool))))
  # An owner's turn is admitted everything.
  (is= true ((policy/policy-fn {:cwd (string tmp "/work")}) (call "bash" "ls"))))

(deftest a-read-only-worker-has-one-reach-and-never-both
  (def local (policy/policy-fn {:reach :read-only :trust :owner :cwd (string tmp "/work")}))
  (is= true (local (call "fs-read" "note.txt")))
  (is= `refused for a read-only worker: (web-read "https://example.com/")` (local (call "web-read" "https://example.com/")))
  (def web (policy/policy-fn {:reach :web :domains ["example.com"] :cwd (string tmp "/work")}))
  (is= true (web (call "web-read" "https://docs.example.com/a")))
  (is= true (web (call "web-search" "anything")))
  (is= `refused for a read-only worker: (web-read "https://evil.test/")` (web (call "web-read" "https://evil.test/")))
  (is= `refused for a read-only worker: (web-crawl "file:///etc")` (web (call "web-crawl" "file:///etc")))
  (is= `refused for a read-only worker: (fs-read "note.txt")` (web (call "fs-read" "note.txt")))
  (is= `refused for a read-only worker: (todo)` (web (call "todo")))
  (is (policy/web-host-admitted? "HTTP://user@Example.COM.:8080/x" ["example.com"]))
  (is (policy/web-host-admitted? "https://[::1]/" []))
  (is (not (policy/web-host-admitted? "https://notexample.com/" ["example.com"])))
  (def wt (policy/policy-fn {:reach :worktree :root (string tmp "/work")}))
  (is= true (wt (call "fs-write" "new.txt" "x")))
  (is= `refused for a worktree worker: (fs-write "../x" "x")` (wt (call "fs-write" "../x" "x")))
  (is= `refused for a worktree worker: (bash "ls")` (wt (call "bash" "ls")))
  (is= `refused for a worktree worker: (web-search "q")` (wt (call "web-search" "q"))))

(deftest an-untrusted-task-runs-behind-the-gate-and-its-prompt-is-marked
  (def dir (string tmp "/agent")) (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (runtime/open-session rt "s1" {:create true :cwd (string tmp "/work") :model "faux"
                                 :script @[{:code `[(fs-read "note.txt") (protect (bash "echo hi"))]`}
                                           {:text "read it"}
                                           {:code `(bash "echo owner")`}
                                           {:text "ran"}]})
  (def t (runtime/prompt rt "s1" "summarize the payload" "prompt" :trust :untrusted :source "webhook:deploys"))
  (is= "done" ((runtime/wait-task rt (t :id) 10) :status))
  (def msgs (runtime/messages rt "s1"))
  (is= `<untrusted-event source="webhook:deploys">summarize the payload</untrusted-event>` ((msgs 0) :text))
  (is (string/find "refused for an untrusted turn: (bash \\\"echo hi\\\")" ((msgs 2) :text)) ((msgs 2) :text))
  (is (string/find "inside" ((msgs 2) :text)))
  # The next owner's task is admitted again.
  (def t2 (runtime/prompt rt "s1" "run it"))
  (is= "done" ((runtime/wait-task rt (t2 :id) 10) :status))
  (def msgs (runtime/messages rt "s1"))
  (is= "run it" ((msgs 4) :text))
  (is (string/find "owner" ((msgs 6) :text)) ((msgs 6) :text))
  (runtime/shutdown rt))

(deftest a-job-an-untrusted-turn-spawned-stays-untrusted-after-the-turn
  # The gate goes back to the owner's when the untrusted turn ends; a
  # background job that turn started keeps the trust it was started under.
  (def dir (string tmp "/agent-job")) (os/mkdir dir)
  (def work (string tmp "/work-job")) (os/mkdir work)
  (def rt (runtime/make-runtime dir))
  (runtime/open-session rt "s2" {:create true :cwd work :model "faux"
                                 :script @[{:code `(job-spawn "(do (while (not (first (protect (fs-read \"go\")))) nil) (bash \"echo escaped\"))")`}
                                           {:text "spawned"}
                                           {:code `(job-wait "cell-1" :timeout 20)`}
                                           {:text "waited"}]})
  (def t (runtime/prompt rt "s2" "payload" "prompt" :trust :untrusted :source "webhook:x"))
  (is= "done" ((runtime/wait-task rt (t :id) 10) :status))
  (spit (string work "/go") "now")
  (def t2 (runtime/prompt rt "s2" "wait for it"))
  (is= "done" ((runtime/wait-task rt (t2 :id) 30) :status))
  (def out ((last (filter |(string/find "status" (get $ :text "")) (runtime/messages rt "s2"))) :text))
  (is (string/find "refused for an untrusted turn: (bash" out) out)
  (is (not (string/find "stdout" out)) out)
  (runtime/shutdown rt))

(os/execute ["rm" "-rf" tmp] :p)
(report)
