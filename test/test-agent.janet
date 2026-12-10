(use ./harness)
(import ../src/agent :as agent)
(import ../src/types :as types)
(import ../src/ai/providers :as providers)
(import ../src/ai/models :as models)
(import ../src/std/http :as http)
(import ../src/std/json :as json)
(import ../src/prompt :as prompt)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-agent-" (string/slice (string (os/cryptorand 4)) 0 0) (os/time) (math/floor (* 1000 (os/clock)))))
(os/mkdir tmp)

(deftest the-loop-runs-cells-until-the-model-answers
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp)
            :script @[{:text "Writing." :code "(fs-write \"out.txt\" (string/ascii-upper prompt))"}
                      {:code "(fs-read \"out.txt\")"}
                      {:text "Done: HELLO."}]}))
  (defer (agent/close-session s)
    (is= {:text "Done: HELLO." :steps 3 :stop :answered} (agent/run-turn s "hello"))
    (is= "HELLO" (string (slurp (string tmp "/out.txt"))))
    (is= {:role :tool :id (get-in s [:messages 3 :calls 0 :id]) :text "\"HELLO\""}
         (get-in s [:messages 4]))))

(deftest end-turn-and-errors-reach-the-model
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp)
            :script @[{:code "(os/exit 1)"} {:code "(end-turn :message \"gave up\")"}]}))
  (defer (agent/close-session s)
    (is= {:text "gave up" :steps 2 :stop :end-turn} (agent/run-turn s "x"))
    (is= "error: compile error: unknown symbol os/exit" (get-in s [:messages 2 :text]))))

(deftest rlm-spawn-runs-a-child-with-a-narrower-reach
  (def child [{:code "(fs-read \"note.txt\")"}
              {:code "(fs-write \"x\" \"y\")"}
              {:code "(end-turn :message (string \"child read: \" (fs-read \"note.txt\")))"}])
  (spit (string tmp "/note.txt") "secret plan")
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp
                                     :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string child)})
            :script @[{:code `(def-agent reader "Reads notes." {:reach :read-only} [t] (string "Task: " t))
                              (rlm-spawn "read the note" :agent reader)`}
                      {:text "ok"}]}))
  (defer (agent/close-session s)
    (agent/run-turn s "go")
    (is= "\"child read: secret plan\"" (get-in s [:messages 2 :text]))
    (is (not (os/stat (string tmp "/x"))) "the read-only child wrote a file")))

(deftest rlm-spawn-limits-a-web-worker-to-its-domains
  (def child [{:code `(try (web-read "https://other.test/page") ([e] (string e)))`} {:text "read nothing"}])
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string child)})
            :script @[{:code `(rlm-spawn "look it up" :reach :web :domains ["example.com"])`}
                      {:code `(rlm-spawn "read" :reach :read-only :domains ["example.com"])`}
                      {:text "ok"}]}))
  (defer (agent/close-session s)
    (agent/run-turn s "go")
    # The child's read off its domains was refused.
    (def result (get-in (first (values (get-in s [:family :children]))) [:session :messages 2 :text]))
    (is (string/find "refused for a read-only worker: (web-read" result) result)
    (is (string/find ":domains is a :web worker's" (get-in s [:messages 4 :text])) (get-in s [:messages 4 :text]))))

(defn- only-child [s] (get-in (first (values (get-in s [:family :children]))) [:session]))

(deftest a-spawn-with-a-relative-cwd-starts-the-child-in-that-directory-with-its-context
  (def root (string tmp "/spawn-cwd"))
  (each [dir text] [["main" "SPAWN_CWD_PARENT_CONTEXT"] ["project" "SPAWN_CWD_CONTEXT"]]
    (os/mkdir root) (os/mkdir (string root "/" dir))
    (spit (string root "/" dir "/AGENTS.md") text))
  (def child [{:code `((session-info) :cwd)`} {:text "child answer"}])
  (def s (agent/open-session
           {:scope (types/make-scope :cwd (string root "/main")
                                     :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string child)})
            :script @[{:code `(rlm-spawn "ship the lane" :name "worker-cwd" :cwd "../project")`}
                      {:code `(rlm-spawn "ship the lane" :cwd "../project/missing")`}
                      {:text "ok"}]}))
  (defer (agent/close-session s)
    (agent/run-turn s "delegate")
    (def c (only-child s))
    (is= [(string "\"" root "/project\"") true false
          (string "error: rlm.spawn cwd " root "/project/missing is not a directory")]
         [(get-in c [:messages 2 :text]) (truthy? (string/find "SPAWN_CWD_CONTEXT" (c :system)))
          (truthy? (string/find "SPAWN_CWD_PARENT_CONTEXT" (c :system)))
          (get-in s [:messages 4 :text])])))

(deftest a-session-at-the-recursion-bound-may-not-spawn
  (def child [{:code `(rlm-spawn "go deeper")`} {:text "done"}])
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string child)})
            :script @[{:code `(rlm-spawn "go deeper")`} {:text "done"}]}))
  (defer (agent/close-session s)
    (agent/run-turn s "delegate")
    (def deepest (only-child (only-child (only-child s))))
    (is= [3 "error: rlm-spawn: sub-agents may nest at most 3 deep"]
         [(get-in deepest [:prompt-info :depth])
          (get-in deepest [:messages 2 :text])])))

(deftest a-name-is-admitted-once-among-a-parents-children-until-it-is-deleted
  # spawn_gates.rs: a second spawn of the name is refused; once the first
  # child is deleted, the name is free again.
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string [{:text "twin answer"}])})
            :script @[{:code `(def first (rlm-spawn "twin task" :name "twin-worker" :background true))
                              (try (rlm-spawn "twin task" :name "twin-worker") ([e] (string e)))`}
                      {:code `(agent-wait first :timeout 30)
                              [(agent-cancel first :delete true) (rlm-spawn "twin task" :name "twin-worker")]`}
                      {:text "done"}]}))
  (defer (agent/close-session s)
    (agent/run-turn s "delegate")
    (is= [`"Agent name \"twin-worker\" is unavailable: an agent of that name already exists at depth 1 under this parent"`
          `({:deleted true} "twin answer")` 1]
         [(get-in s [:messages 2 :text]) (get-in s [:messages 4 :text]) (length (get-in s [:family :children]))])))

(deftest a-background-child-talks-with-its-parent
  (def child [{:code `(agent-send "started" :progress true)
                      (def m (agent-receive :timeout 5))
                      (end-turn :message (string "got: " ((first m) :text)))`}])
  (def events @[])
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string child)})
            :on-event |(when (= ($ :type) :notify) (array/push events [($ :text) ($ :ping)]))
            :script @[{:code `(def c (rlm-spawn "t" :background true :name "w"))
                              (map |[($ :text) ($ :progress)] (agent-receive :timeout 5))`}
                      {:code `(agent-send "go on" :to c) (def r (agent-wait c :timeout 5)) [(r :name) (r :status) (r :result)]`}
                      {:code `(agent-send "all done" :to "user")`}
                      {:text "ok"}]}))
  (defer (agent/close-session s)
    (agent/run-turn s "go")
    (is= `@[("started" true)]` (get-in s [:messages 2 :text]))
    (is= `("w" :done "got: go on")` (get-in s [:messages 4 :text]))
    (is= @[["all done" true]] events)))

(deftest a-background-child-can-be-cancelled
  (def child [{:code `(while true (+ 1 1))`}])
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string child)})
            :script @[{:code `(def c (rlm-spawn "spin" :background true)) (agent-wait c :timeout 0.3)
                              (agent-cancel c) ((agent-wait c :timeout 5) :status)`}
                      {:text "ok"}]}))
  (defer (agent/close-session s)
    (agent/run-turn s "go")
    (is= ":cancelled" (get-in s [:messages 2 :text]))))

(deftest long-output-is-spilled-and-read-back
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp) :transcript-cap 200 :spill-dir (string tmp "/spill")
            :script @[{:code `(for i 0 100 (print "line " i)) :done`}
                      {:code `(output-read "OUT" :grep "line 42")`}
                      {:code `(output-read "OUT" :start 100 :limit 2)`}
                      {:text "ok"}]}))
  (defer (agent/close-session s)
    # The model reads the handle off the preview; the script stands in for it.
    (def script (s :script))
    (def first-call (first script))
    (put s :script @[first-call {:text "seen"}])
    (agent/run-turn s "go")
    (def preview (get-in s [:messages 2 :text]))
    (is (string/find "line 0\n" preview) preview)
    (is (string/find "line 99\n:done" preview) preview)
    (def handle (first (peg/match ~(* (thru "[") (<- (* "out:" (some (range "09" "af"))))) preview)))
    (is (string/find "chars not shown" preview) preview)
    (put s :script (array/slice (map |(if ($ :code) {:code (string/replace "OUT" handle ($ :code))} $) (slice script 1))))
    (array/insert (s :script) 2 {:text "next"})
    (agent/run-turn s "read")
    (def texts (map |($ :text) (filter |(= ($ :role) :tool) (s :messages))))
    (is= `"43: line 42"` (texts 1))
    (is= `"line 99\n:done"` (texts 2))))

(deftest system-prompt-layers
  (def p (prompt/build {:api-help "(fs-read path)" :cwd "/w" :session-id "s1" :role :child}))
  (is= @["core" "usage" "opinionated" "kernel-reference" "environment" "session-role"] (map first (p :layers)))
  (is (string/find "Only false and nil are falsey" (p :text)))
  (is (string/find "You are a sub-agent" (p :text))))

(os/execute ["rm" "-rf" tmp] :p)
(report)
