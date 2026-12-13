# The TUI's views in a real terminal: tmux runs `prime-agent`, the test
# types into it and reads the screen, waiting for what it expects to appear.
# Each test runs its own tmux server (its own -S socket) on a fresh agent
# dir: the todo tray, the question panel, `/btw`, `!` commands, the bash
# view, the context window, the agents view, the /mcp page, the /login list,
# /autonomous and /traces, and the masked MCP token prompt.
(use ./harness)
(import ../src/std/json :as json)
(import ../src/mcp_catalog :as mcp-catalog)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-tmux-views-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def null (file/open "/dev/null" :w))
(def janet-bin (or (dyn *executable*) "janet"))

(defn launch
  ```Start the TUI under a tmux server of its own, in a fresh agent dir
  `<tmp>/<name>`, on the faux model with `script` (its turns) and extra
  environment `env` ("K=V" shell words). Returns {:dir :tmux :screen
  :wait-for :stop}.```
  [name script &named env]
  (def base (string tmp "/" name))
  (os/mkdir base)
  (def dir (string base "/agent"))
  (def socket (string base "/tmux.sock"))
  (def script-path (string base "/script.json"))
  (spit script-path (json/encode script))
  (defn tmux [& args]
    (def p (os/spawn ["tmux" "-S" socket ;args] :p {:out :pipe :err :pipe}))
    (def out (ev/read (p :out) :all))
    (os/proc-wait p)
    (string (or out "")))
  (defn screen [] (tmux "capture-pane" "-p" "-t" "pa"))
  (defn wait-for [& texts]
    (var s (screen))
    (def deadline (+ (os/clock :monotonic) 20))
    (while (and (not (all |(string/find $ s) texts)) (< (os/clock :monotonic) deadline))
      (ev/sleep 0.05)
      (set s (screen)))
    s)
  (tmux "new-session" "-d" "-s" "pa" "-x" "120" "-y" "40"
        (string "env PRIME_AGENT_DIR=" dir " PRIME_AGENT_TELEMETRY=1 " (string/join (or env []) " ") " "
                janet-bin " " (os/cwd) "/bin/prime-agent --model faux --script " script-path))
  {:dir dir :tmux tmux :screen screen :wait-for wait-for
   :stop (fn []
           (when (= 0 (os/execute ["tmux" "-S" socket "has-session" "-t" "pa"] :p {:out null :err null}))
             (tmux "kill-server"))
           (os/execute [janet-bin "bin/prime-agent" "shutdown" "--force"] :pe
                       (merge (os/environ) {"PRIME_AGENT_DIR" dir :out null :err null})))})

(defn type-in "Type into the TUI: tmux send-keys arguments." [t & ks] ((t :tmux) "send-keys" "-t" "pa" ;ks))

(defmacro has "Assert that screen `s` shows `text`." [s text] ~(is (string/find ,text ,s) ,s))

(if (not= 0 (os/execute ["sh" "-c" "command -v tmux"] :p {:out null}))
  # Skipped, not failed: tmux is what these tests drive.
  (print "  skip tui-views-in-tmux: tmux is not installed")
  (do
    (deftest the-todo-tray-docks-and-folds-and-a-question-is-answered
      (def t (launch "todo-question"
                     [{:code `(todo :set [{:text "Read the parser" :status "done"} {:text "Fix the lexer" :status "in_progress"}
                                          "Run the suite" "Write the notes" "Review" "Ship it"])`}
                      {:code `(ask "Which colour?" ["red" "blue"])`}
                      {:text "noted"}]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "go" "Enter")
        # The question waits for this client: the panel takes the keys.
        (def s1 ((t :wait-for) "Which colour?" "Other…"))
        (has s1 "Todos 1/6 · Alt+T expand")
        (has s1 "▸ Fix the lexer")
        (has s1 "+1 more")
        (type-in t "Down" "Enter")
        (def s2 ((t :wait-for) "— answered"))
        (has s2 `:answer "blue"`)
        (type-in t "M-t")
        (has ((t :wait-for) "Alt+T collapse") "○ Ship it")))

    (deftest a-form-of-questions-is-answered-one-at-a-time
      (def t (launch "form"
                     [{:code `(ask [(question :db "Which database?" :choices [(choice "pg" "Postgres" :description "in compose") "sqlite"])
                                    (question :keep "Keep these files?" :kind :deck :cards ["a.txt" "b.txt"])]
                                   :context "Compose already runs **Postgres**.")`}
                      {:text "noted"}]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "go" "Enter")
        (def s1 ((t :wait-for) "Which database? (1/2)" "1 more question"))
        (has s1 "Compose already runs Postgres.")
        (has s1 "in compose")
        # A note on Postgres, then pick it with its digit.
        (type-in t "n")
        ((t :wait-for) "Write a note on this option")
        (type-in t "pin 16" "Enter")
        ((t :wait-for) "✎ note")
        (type-in t "1")
        (def s2 ((t :wait-for) "Keep these files? (2/2)" "Card 1/2"))
        (has s2 "✓ Which database? → Postgres")
        (type-in t "Right")
        ((t :wait-for) "1 yes · 0 no · 0 skipped")
        (type-in t "Left")
        ((t :wait-for) "Every card is called")
        (type-in t "Enter")
        (def s3 ((t :wait-for) "— answered"))
        (has s3 `:db "pg"`)
        (has s3 `:keep @[true false]`)
        (has s3 `:note "pin 16"`)))

    (deftest btw-and-bang-commands-stay-beside-the-conversation
      (def t (launch "btw-bang" [{:text "it is blue because of scattering"} {:text "the sun is lower"}
                                 {:text "main answer"}]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "/btw why is the sky blue?" "Enter")
        (def s1 ((t :wait-for) "it is blue because of scattering" "Esc close"))
        (has s1 "/btw why is the sky blue?")
        # A `!` in the pane runs there; a follow-up is asked in the same thread.
        (type-in t "!echo pane-$((2*3))" "Enter")
        ((t :wait-for) "│ pane-6" "✓ exit 0")
        (type-in t "and at sunset?" "Enter")
        (has ((t :wait-for) "the sun is lower" "Esc close") "› and at sunset?")
        (type-in t "Escape")
        # The pane's command never reached the conversation.
        (var s ((t :screen)))
        (def deadline (+ (os/clock :monotonic) 20))
        (while (and (string/find "Esc close" s) (< (os/clock :monotonic) deadline))
          (ev/sleep 0.05)
          (set s ((t :screen))))
        (is (not (string/find "pane-6" s)) s)
        (type-in t "!echo bang-$((6*7))" "Enter")
        (def s2 ((t :wait-for) "✓ exit 0"))
        (has s2 "$ echo bang-$((6*7))")
        (has s2 "│ bang-42")
        (type-in t "!!exit 3" "Enter")
        (has ((t :wait-for) "✖ exit 3") "not in the context")
        # The next turn is the model's: the side question took nothing from it.
        (type-in t "go" "Enter")
        (has ((t :wait-for) "— answered") "main answer")))

    (deftest the-bash-and-context-views-read-the-session
      (def t (launch "bash-context" [{:code `(+ 40 2)`} {:text "forty-two"}]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "go" "Enter")
        ((t :wait-for) "— answered")
        (type-in t "/bash" "Enter")
        (def s1 ((t :wait-for) "Bash " "Enter output"))
        (has s1 "(+ 40 2)")
        (type-in t "Enter")
        # The detail of the first row (the kernel's own boot cells come first).
        (has ((t :wait-for) "Esc back") "$ (")
        (type-in t "Escape" "Escape")
        (type-in t "M-x")
        (def s2 ((t :wait-for) "Cell results" "Auto-compaction"))
        (has s2 "System prompt")
        (has s2 "on at 80%")
        (type-in t "Escape")))

    (deftest the-agents-view-follows-a-child-and-cancels-it
      # The child waits on its parent (a busy loop would run into the step budget).
      (def child (json/encode [{:code `(agent-receive :timeout 600)`}]))
      (def t (launch "agents" [{:code `(rlm-spawn "spin forever" :background true :name "spinner")`} {:text "spawned"}]
                     :env [(string "PRIME_AGENT_FAUX_CHILD_SCRIPT='" child "'")]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "go" "Enter")
        ((t :wait-for) "— answered")
        (type-in t "/agents" "Enter")
        (def s1 ((t :wait-for) "spinner  running"))
        (has s1 "1 running")
        (type-in t "Down")
        (has ((t :wait-for) "›     ● spinner") "spinner  running")
        (type-in t "C-x")
        (has ((t :wait-for) "spinner  cancelled") "0 running")
        (type-in t "M-p")
        ((t :wait-for) "messages paused")))

    (deftest the-agents-view-renames-and-replies-to-a-saved-session
      # /clone leaves the first session behind: it lists under Saved.
      (def t (launch "agents-saved" [{:text "first answer"} {:text "reply answer"}]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "hello" "Enter")
        ((t :wait-for) "first answer")
        (type-in t "/clone" "Enter")
        ((t :wait-for) "> ")
        (type-in t "/agents" "Enter")
        (has ((t :wait-for) "Saved  this folder · 1") "hello")
        (type-in t "Down" "C-r")
        (type-in t "-l" "greeting")
        (type-in t "Enter")
        (has ((t :wait-for) "renamed to greeting") "› ● greeting")
        (type-in t "Space")
        (type-in t "-l" "again please")
        (type-in t "Enter")
        ((t :wait-for) "sent to greeting")
        # The reply ran in the saved session: its transcript has it.
        (type-in t "Enter")
        ((t :wait-for) "again please")))

    (deftest the-mcp-page-the-login-list-and-the-text-commands-answer
      # An MCP server in the agent dir's settings: the stdio fixture.
      (def base (string tmp "/pages"))
      (os/mkdir base)
      (os/mkdir (string base "/agent"))
      (spit (string base "/agent/settings.json")
            (json/encode {:mcpServers {:fixture {:command janet-bin
                                                 :args [(string (os/cwd) "/test/mcp-fixture-server.janet") (string base "/mcp.log")]}}}))
      (def t (launch "pages" [{:text "ready"}]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        # /mcp: the server, its transport, its state and its tools.
        (type-in t "/mcp" "Enter")
        (def mcp ((t :wait-for) "MCP servers" "fixture" "tools"))
        (has mcp "● fixture  stdio")
        (has mcp "connected")
        (type-in t "Escape")
        # /login: the sign-ins, then the API-key providers, filtered by typing.
        (type-in t "/login" "Enter")
        ((t :wait-for) "Log in" "type to filter")
        (type-in t "-l" "openai")
        (has ((t :wait-for) "Log in  openai") "OpenAI")
        (type-in t "Escape" "Escape")
        # /autonomous and /traces answer as rows in the chat.
        (type-in t "/autonomous status" "Enter")
        ((t :wait-for) "[autonomous-status: off]")
        (type-in t "/traces" "Enter")
        (has ((t :wait-for) "Trace Sharing") "Automatic uploads: Disabled")))

    (deftest an-mcp-token-is-pasted-masked-and-kept-out-of-the-screen-and-history
      # A catalog service that collects one key (its endpoint answers
      # nothing, so the token is saved with its verification pending).
      (def base (string tmp "/paste"))
      (os/mkdir base)
      (def agent (string base "/agent"))
      (os/mkdir agent)
      (def url "https://acme.invalid/mcp")
      (def service {:server "acme" :service "acme" :label "Acme" :url url :aliases [] :transport {:type "http" :url url}
                    :auth {:strategy "api_key" :clientRegistration "unknown"}
                    :setup {:status "requires-setup" :reason "paste a key"
                            :fields [{:id "ACME_API_KEY" :label "ACME_API_KEY" :required true :kind "api-key"}]}
                    :verification {:status "unverified"} :legacyBuiltin false :provenance [{:source "prime"}]})
      (mcp-catalog/refresh (mcp-catalog/make-refresher agent :fetcher (fn [&] {:body (json/encode {:version 2 :counts {} :entries [service]})}))
                           {"PI_OFFLINE" "0"})
      (def secret "sk-acme-SECRET-4242")
      (def t (launch "paste" [{:text "ready"}] :env ["PI_OFFLINE=1"]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "/mcp paste acme" "Enter")
        ((t :wait-for) "Paste the Acme API key for acme:")
        (type-in t "-l" secret)
        (def masked ((t :wait-for) (string/repeat "•" (length secret))))
        (is (not (string/find secret masked)) masked)
        (type-in t "Enter")
        (def done ((t :wait-for) "Saved the token for acme; verification pending"))
        (is (not (string/find secret done)) done)
        # The credential holds it; the editor's history recalls the command only.
        (is= secret (get-in (json/decode (slurp (string agent "/auth.json")) :string) ["mcp:acme" "bearer"]))
        (type-in t "Up")
        (def recalled ((t :wait-for) "> /mcp paste acme"))
        (is (not (string/find secret recalled)) recalled)
        # Nothing else the agent dir keeps (transcripts, logs, the store) holds it.
        (def holders (string/trim (let [p (os/spawn ["grep" "-rl" secret agent] :p {:out :pipe})]
                                    (def out (ev/read (p :out) :all))
                                    (os/proc-wait p)
                                    (string (or out "")))))
        (is= (string agent "/auth.json") holders)
        # Esc cancels a prompt.
        (type-in t "C-u" "/mcp paste acme" "Enter")
        ((t :wait-for) "Paste the Acme API key")
        (type-in t "Escape")
        ((t :wait-for) "Paste cancelled")))))

(os/execute ["rm" "-rf" tmp] :p)
(report)
