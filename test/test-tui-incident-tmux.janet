# The incident workstream's TUI parts in a real terminal (test/tui_tmux.janet):
# a window whose daemon shuts down on purpose waits for one to come back and
# reattaches; the agents view shows the daemon log's incident notice, which
# Esc dismisses; /update confirms, runs the update and lands its outcome as
# a row.
(use ./harness)
(use ./tui_tmux)
(import ../src/std/json :as json)
(import ../src/incident/entries :as entries)

(def- null (file/open "/dev/null" :w))
(def- janet-bin (or (dyn *executable*) "janet"))

(defn- agent-dir
  "The agent dir `launch` will use for test `name`, made ahead so a test can put files in it."
  [name]
  (os/mkdir (string tmp "/" name))
  (def dir (string tmp "/" name "/agent"))
  (os/mkdir dir)
  dir)

(if (tmux-missing?)
  (print "  skip tui-incident-in-tmux: tmux is not installed")
  (do
    (deftest a-window-whose-daemon-shuts-down-waits-for-one-and-reattaches
      (def t (launch "shutdown-wait" [{:text "ok"}]))
      (var d nil)
      (defer (do ((t :stop)) (when d (os/proc-wait d)))
        ((t :wait-for) "faux:off")
        (os/execute [janet-bin "bin/prime-agent" "shutdown" "--force"] :pe
                    (merge (os/environ) {"PRIME_AGENT_DIR" (t :dir) :out null :err null}))
        # The announced stop: the window stays and waits, starting no daemon itself.
        ((t :wait-for) "waiting for it to come back")
        (is (not (os/stat (string (t :dir) "/daemon.port"))))
        # A daemon comes back within the minute: the window reattaches to it.
        (set d (os/spawn [janet-bin "bin/prime-agent" "--mode" "daemon" "--agent-dir" (t :dir)] :pe
                         (merge (os/environ) {"PRIME_AGENT_TELEMETRY" "1" :out null :err null})))
        (def s ((t :wait-for) "reconnected"))
        (is (string/find "Daemon restarted" s) s)
        (is ((t :alive?)))))

    (deftest the-agents-view-shows-the-incident-notice-until-esc-dismisses-it
      (def dir (agent-dir "incident-notice"))
      (os/mkdir (string dir "/logs"))
      (spit (string dir "/logs/agent.jsonl")
            (string (json/encode {:ts (entries/iso-time (- (* 1000 (os/clock :realtime)) 120000)) :level "warn"
                                  :component "coding-agent.daemon-supervisor"
                                  :msg "Session worker 5b1d3aeb91ee stderr: uncaught exception: Error: write EPIPE"})
                    "\n"))
      (def t (launch "incident-notice" [{:text "ok"}]))
      (defer ((t :stop))
        ((t :wait-for) "faux:off")
        (type-in t "/agents" "Enter")
        (def s ((t :wait-for) "run prime-agent incident"))
        (is (string/find "⚠ worker 5b1d3aeb91ee crashed at" s) s)
        # Esc dismisses the notice first, and the view stays open.
        (type-in t "Escape")
        (def s2 ((t :wait-for) "Incident notice dismissed"))
        (is (not (string/find "crashed at" s2)) s2)
        # The view stays open (its status line replaces the key hint).
        (is (string/find "Agents  " s2) s2)
        # With no notice left, Esc closes the view.
        (type-in t "Escape")
        (is (not (string/find "Agents  " ((t :wait-gone) "Agents  "))))))

    (deftest update-confirms-runs-and-lands-its-outcome-as-a-row
      (def t (launch "update" [{:text "ok"}]))
      (defer ((t :stop))
        ((t :wait-for) "faux:off")
        (type-in t "/update now" "Enter")
        ((t :wait-for) "Usage: /update")
        (type-in t "/update" "Enter")
        (def s ((t :wait-for) "Update Prime Agent"))
        (is (string/find "your sessions and configuration (~/.prime/agent) are never touched." s) s)
        (type-in t "y")
        ((t :wait-for) "Updating — downloading and installing the latest build…")
        # A checkout is no installed build: the update's own refusal is the row.
        (is (string/find "not owned by the Prime Agent installer" ((t :wait-for) "not owned by the Prime Agent installer"))))))
  )

(os/execute ["rm" "-rf" tmp] :p)
(report)
