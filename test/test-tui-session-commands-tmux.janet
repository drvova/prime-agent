# The TUI's session commands in a real terminal (test/tui_tmux.janet), each
# driven as a user types it: /list, /switch and /exit; /session; /logout;
# /profile; /telemetry; /plugins; /export and /import; /share with a stand-in
# GitHub CLI.
(use ./harness)
(use ./tui_tmux)
(import ../src/std/json :as json)

(defn- agent-dir
  "Test `name`'s agent dir, made before its launch so a file can be put there first."
  [name]
  (os/mkdir (string tmp "/" name))
  (def dir (string tmp "/" name "/agent"))
  (os/mkdir dir)
  dir)

(if (tmux-missing?)
  (print "  skip tui-session-commands-in-tmux: tmux is not installed")
  (do
    (deftest list-numbers-the-live-sessions-switch-follows-one-and-exit-leaves
      (def t (launch "list" [{:text "one"} {:text "two"}]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "first" "Enter")
        ((t :wait-for) "one")
        (type-in t "/list" "Enter")
        (def s ((t :wait-for) "switch with /switch"))
        (is (string/find "Sessions" s) s)
        (is (string/find "* 1. " s) s)
        (def first-id ((peg/match ~(thru (* "* 1. " (thru "(") (<- (to ")")))) s) 0))
        (type-in t "Escape")
        ((t :wait-gone) "switch with /switch")
        (type-in t "/switch 1" "Enter")
        ((t :wait-for) "already attached to that session")
        (type-in t "/new" "Enter")
        ((t :wait-for) "started session")
        (type-in t "/list" "Enter")
        (def s2 ((t :wait-for) "  2. "))
        (is (string/find (string "(" first-id ")") s2) s2)
        (type-in t "Escape")
        ((t :wait-gone) "switch with /switch")
        (type-in t (string "/switch " first-id) "Enter")
        # The note is in the switched-to session's chat, under its rows.
        ((t :wait-for) "one")
        (is (string/find (string "switched to session " first-id) ((t :wait-for) "switched to session")))
        (type-in t "/exit" "Enter")
        (def deadline (+ (os/clock :monotonic) 20))
        (while (and ((t :alive?)) (< (os/clock :monotonic) deadline)) (ev/sleep 0.05))
        (is (not ((t :alive?))) "the window left")))

    (deftest session-opens-its-counts-in-the-info-panel
      (def t (launch "session" [{:code "(+ 1 2)"} {:text "three"}]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "add" "Enter")
        ((t :wait-for) "three")
        (type-in t "/session" "Enter")
        (def s ((t :wait-for) "Tool Results:"))
        (each text ["User: 1" "Assistant: 2" "Tool Calls: 1" "Tool Results: 1" "Total: 3" "Esc close"]
          (is (string/find text s) s))
        (type-in t "Escape")
        (is (not (string/find "Session Info" ((t :wait-gone) "Session Info"))))))

    (deftest logout-removes-a-stored-key
      (def dir (agent-dir "logout"))
      (spit (string dir "/auth.json") (json/encode {"openai" {"type" "api_key" "key" "sk-test"}}))
      (def t (launch "logout" [{:text "ok"}]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "/logout" "Enter")
        (def s ((t :wait-for) "Choose a credential to remove."))
        (is (string/find "› OpenAI" s) s)
        (type-in t "Enter")
        ((t :wait-for) "Removed stored API key for OpenAI.")
        (is (empty? (json/decode (slurp (string dir "/auth.json")) :string)))
        (type-in t "/logout" "Enter")
        ((t :wait-for) "No stored credentials to remove.")))

    (deftest profile-saves-and-names-the-profile-new-sessions-use
      (def t (launch "profile" [{:text "ok"}]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "/profile new work" "Enter")
        ((t :wait-for) "saved profile work; new sessions use it")
        (is (os/stat (string (t :dir) "/profiles/work.json")))
        (type-in t "/profile" "Enter")
        ((t :wait-for) "new sessions use profile work (profiles: work)")
        (type-in t "/profile home" "Enter")
        ((t :wait-for) "profile 'home' does not exist; /profile new home saves one")))

    (deftest telemetry-says-why-and-saves-the-switch
      (def t (launch "telemetry" [{:text "ok"}]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "/telemetry" "Enter")
        ((t :wait-for) "Telemetry is on")
        # PRIME_AGENT_TELEMETRY=1 (the launcher's) keeps it on whatever the settings say.
        (type-in t "/telemetry off" "Enter")
        ((t :wait-for) "Saved telemetry off in settings, but it stays on")
        (is= false (get-in (json/decode (slurp (string (t :dir) "/settings.json"))) [:telemetry :enabled]))
        (type-in t "/telemetry maybe" "Enter")
        ((t :wait-for) "Usage: /telemetry [status|on|off]")))

    (deftest plugins-opens-the-mcp-page-filtered
      (def dir (agent-dir "plugins"))
      (spit (string dir "/settings.json")
            (json/encode {:mcpServers {:fixture {:command (dyn *executable*)
                                                 :args [(string (os/cwd) "/test/mcp-fixture-server.janet")
                                                        (string tmp "/plugins/mcp.log")]}}}))
      (def t (launch "plugins" [{:text "ok"}]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "/plugins nothing" "Enter")
        (is (string/find "no server matches" ((t :wait-for) "no server matches")))
        (type-in t "Escape")
        ((t :wait-gone) "MCP servers")
        (type-in t "/plugins fix" "Enter")
        (def s ((t :wait-for) "● fixture"))
        (is (string/find "MCP servers  1  fix" s) s)))

    (deftest export-writes-the-session-and-import-reads-it-back
      (def work (string tmp "/export-work"))
      (os/mkdir work)
      (def t (launch "export" [{:text "first answer"} {:text "second answer"}] :cwd work))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "first" "Enter")
        ((t :wait-for) "first answer")
        (type-in t "/export" "Enter")
        (def s ((t :wait-for) "Session exported to: "))
        (def html ((peg/match ~(thru (* "Session exported to: " (<- (to "\n")))) s) 0))
        (is (string/find "<html" (slurp (string/trim html))) html)
        (type-in t "/export kept.jsonl" "Enter")
        ((t :wait-for) "kept.jsonl")
        (def kept (string work "/kept.jsonl"))
        (is (string/find "first answer" (slurp kept)))
        # The session goes on; the import puts it back as the file holds it.
        (type-in t "second" "Enter")
        ((t :wait-for) "second answer")
        (type-in t (string "/import " kept) "Enter")
        ((t :wait-for) "Replace current session with")
        (type-in t "y")
        ((t :wait-for) "Session imported from:")
        (is (not (string/find "second answer" ((t :wait-gone) "second answer"))))))

    (deftest share-uploads-a-gist-with-the-github-cli
      (def stub (string tmp "/gh-stub"))
      (os/mkdir stub)
      (spit (string stub "/gh")
            (string "#!/bin/sh\n"
                    "case \"$1\" in\n"
                    "  auth) exit 0 ;;\n"
                    "  gist) [ -f \"$4\" ] || { echo 'upload file missing' >&2; exit 1; }\n"
                    "        echo https://gist.github.com/testuser/abc123 ;;\n"
                    "esac\n"))
      (os/chmod (string stub "/gh") 8r755)
      (def tmpdir (string tmp "/share-tmp"))
      (os/mkdir tmpdir)
      (def t (launch "share" [{:text "ok"}] :env [(string "PATH=" stub ":" (os/getenv "PATH")) (string "TMPDIR=" tmpdir)]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "hello" "Enter")
        ((t :wait-for) "ok")
        (type-in t "/share" "Enter")
        (def s ((t :wait-for) "Gist: https://gist.github.com/testuser/abc123"))
        (is (string/find "Share URL: https://pi.dev/session/#abc123" s) (string "screen: " s))
        # The export it uploaded is gone.
        (is= @[] (filter |(string/has-prefix? "prime-agent-share-" $) (os/dir tmpdir)))))

    (deftest share-cancelled-with-escape-stops-the-github-cli
      (def stub (string tmp "/gh-hang"))
      (os/mkdir stub)
      (def started (string tmp "/gh-hang/started"))
      # The upload never finishes: it records its pid, then becomes a long sleep.
      (spit (string stub "/gh")
            (string "#!/bin/sh\n"
                    "case \"$1\" in\n"
                    "  auth) exit 0 ;;\n"
                    "  gist) echo $$ > " started "; exec sleep 600 ;;\n"
                    "esac\n"))
      (os/chmod (string stub "/gh") 8r755)
      (def tmpdir (string tmp "/share-hang-tmp"))
      (os/mkdir tmpdir)
      (def t (launch "share-hang" [{:text "ok"}] :env [(string "PATH=" stub ":" (os/getenv "PATH")) (string "TMPDIR=" tmpdir)]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "/share" "Enter")
        ((t :wait-for) "Creating gist")
        (def deadline (+ (os/clock :monotonic) 20))
        (while (and (not (os/stat started)) (< (os/clock :monotonic) deadline)) (ev/sleep 0.05))
        (def pid (string/trim (slurp started)))
        (type-in t "Escape")
        ((t :wait-for) "Share cancelled")
        # gh is stopped, and the export it was given is removed once it has gone.
        (def deadline (+ (os/clock :monotonic) 20))
        (while (and (or (os/stat (string "/proc/" pid))
                        (not (empty? (filter |(string/has-prefix? "prime-agent-share-" $) (os/dir tmpdir)))))
                    (< (os/clock :monotonic) deadline))
          (ev/sleep 0.05))
        (is (nil? (os/stat (string "/proc/" pid))) "gh still runs")
        (is= @[] (filter |(string/has-prefix? "prime-agent-share-" $) (os/dir tmpdir)))
        (is (not (string/find "Share URL" ((t :wait-gone) "Creating gist"))))))))

(report)
