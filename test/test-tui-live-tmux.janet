# The live line, the run summary and a cell's diffs in a real terminal
# (test/tui_tmux.janet): a quiet model shows the stall, the run's end its
# summary, and a click on a diffs summary opens the cell's tinted rows; the
# exit event carries what the run counted.
(use ./harness)
(use ./tui_tmux)
(import ../src/std/json :as json)
(import ../src/std/http :as http)

# Telemetry on (the harness's PI_OFFLINE cleared, `telemetered`), its events
# read from the agent dir's local mirror; the agent dir names this loopback
# catalog, which serves none, so the daemon never reaches the published one.
(def- catalog-server (http/serve "127.0.0.1" 0 (fn [_] {:status 404 :body "no catalog"})))
(def- catalog-url (string "http://127.0.0.1:" (in (net/localname catalog-server) 1) "/catalog.v1.json"))

(defn- telemetered
  "`launch` test `name` with telemetry on and the loopback catalog."
  [name script &named cwd]
  (os/mkdir (string tmp "/" name))
  (os/mkdir (string tmp "/" name "/agent"))
  (spit (string tmp "/" name "/agent/settings.json") (json/encode {:catalogUrl catalog-url}))
  (launch name script :env ["PI_OFFLINE="] :cwd cwd))

(defn- send-raw "Send `bytes` to the TUI as terminal input." [t bytes]
  ((t :tmux) "send-keys" "-t" "pa:0" "-H" ;(map |(string/format "%02x" $) bytes)))

(defn- exit-events
  "Leave the TUI with /quit and read its exit's events (by name) from the agent dir's telemetry mirror."
  [t]
  (type-in t "/quit" "Enter")
  (def deadline (+ (os/clock :monotonic) 10))
  (while (and ((t :alive?)) (< (os/clock :monotonic) deadline)) (ev/sleep 0.05))
  (tabseq [line :in (string/split "\n" (slurp (string (t :dir) "/telemetry.jsonl")))
          :when (not (empty? line))
          :let [e (json/decode line)]]
    (e :name) (e :properties)))

(if (tmux-missing?)
  (print "  skip tui-live-in-tmux: tmux is not installed")
  (do
    (deftest a-quiet-model-shows-the-stall-and-the-run-ends-with-its-summary
      (def t (telemetered "stall" [{:delayMs 4000 :text "late reply"}]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "go" "Enter")
        (is (string/find "Waiting · " ((t :wait-for) "Waiting · ")))
        (def s ((t :wait-for) "Waiting on the model"))
        (is (peg/match ~(* (thru "Waiting on the model · ") (some (range "09")) "s · quiet " (some (range "09")) "s") s) s)
        (def done ((t :wait-for) "Worked for"))
        (is (string/find "late reply" done) done)
        (is (peg/match ~(thru (* "Worked for " (some (range "09")) "s · 0 tool calls · " (some (+ (range "09") (set ".kM"))) " tokens")) done) done)
        (is (not (string/find "Waiting on the model" done)) done)
        (def props ((exit-events t) "tui exit"))
        (is= [1 1] [(props :tui_stall_shown_count) (props :feature_summary_completed_count)])))

    (deftest a-click-on-a-diffs-summary-opens-the-cells-tinted-rows
      (def work (string tmp "/diff-work"))
      (os/mkdir work)
      (def t (telemetered "diffs" [{:code "(fs-write \"notes.txt\" \"hello\\n\")"} {:text "wrote it"}] :cwd work))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "write" "Enter")
        (def s ((t :wait-for) "wrote it"))
        (def lines (string/split "\n" s))
        (def at (find-index |(string/find "notes.txt +1 -0" $) lines))
        (is at s)
        (send-raw t (string "\e[<0;8;" (inc at) "M\e[<0;8;" (inc at) "m"))
        (def opened ((t :wait-for) "▾ "))
        (is (string/find "1 + hello" opened) opened)
        # The added row is on the theme's added tint (prime: #015f00).
        (def colored ((t :tmux) "capture-pane" "-p" "-e" "-t" "pa"))
        (def row (find |(string/find "1 + " $) (string/split "\n" colored)))
        (is (and row (string/find "48;2;1;95;0" row)) row)
        (def events (exit-events t))
        (def props (events "tui exit"))
        (is= [1 1] [(props :tui_live_tool_timer_count) (props :tui_click_count)])
        # The click on the summary is a diff toggle, not the card's.
        (def toggled (events "tui blocks toggled"))
        (is= [0 0 1] [(toggled :card_toggle_count) (toggled :thinking_toggle_count) (toggled :diff_toggle_count)])))))

(:close catalog-server)
(os/execute ["rm" "-rf" tmp] :p)
(report)
