# The live line under the chat while a run works, and the summary row it
# leaves (pa-tui `chat.rs` `WorkingState`/`render_loader`,
# `session_ui/stream.rs` `start_loader`/`track_stream_activity`,
# `session_ui/apply.rs` `end_run`): a spinner, what the run is doing
# (Waiting, Thinking, Writing, Writing code, Running <the cell's title>),
# how long it has run and the tokens it streamed; a run whose model has been
# quiet for `quiet-after` seconds with no cell running says `Waiting on the
# model · <elapsed> · quiet <secs>`. The stop key's chip sits flush right.
# The run's end adds `Worked for <elapsed> · N tool calls · T tokens` (with
# the prompt cache's hit rate while it fits) to the chat.
#
# The app holds the run's state as :working (nil when no run is shown):
#   {:since :heard (wall-clock ms: the run's start, the last frame heard)
#    :activity :download :tokens (completed output) :streamed-chars
#    :streamed-usage :labels ([id title] of the cells running) :calls
#    :total (the run's settled tokens) :cache {:input :read :write}}
# Times come from the app's :now-ms (the run loop sets it before each
# message and each frame), so everything here is pure.
#
# Telemetry, counted on `tui exit`: each cell that starts its live timer
# (`tui_live_tool_timer_count`), each stall a frame showed once the session
# is heard again (`tui_stall_shown_count`), each summary row
# (`feature_summary_completed_count`).

(import ./width :as width)
(import ./chat :as chat)
(import ./status :as status)
(import ./keybindings :as kb)

(def quiet-after "Seconds of silence while the model streams before the line says it waits on the model." 3)
(def- tool-label-width "The most columns a running cell's title takes on the line." 48)
(def- tool-activity "Executing")

(def- frames
  "The spinner per activity: an orbit while waiting, a filling column while
  writing, a dense spin for code, a pulse while executing; thinking keeps
  the classic frames."
  {"Waiting" ["⠈" "⠐" "⠠" "⢀" "⡀" "⠄" "⠂" "⠁"]
   "Writing" ["⡀" "⡄" "⡆" "⡇" "⣇" "⣧" "⣷" "⣿" "⣾" "⣼" "⣸" "⢸" "⠸" "⠘" "⠈" "⠀"]
   "Writing code" ["⣾" "⣽" "⣻" "⢿" "⡿" "⣟" "⣯" "⣷"]
   "Executing" ["⠂" "⠆" "⠖" "⠶" "⠷" "⠿" "⠷" "⠶" "⠖" "⠆"]
   :classic ["⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏"]})

(defn elapsed-text
  "Whole seconds `secs` as the line writes them: 7s, 2m 05s, 1h 02m 05s, 1d 01h 02m 05s."
  [secs]
  (def s (% secs 60))
  (def mins (div secs 60))
  (def m (% mins 60))
  (def hours (div mins 60))
  (cond
    (zero? mins) (string/format "%ds" s)
    (zero? hours) (string/format "%dm %02ds" m s)
    (< hours 24) (string/format "%dh %02dm %02ds" hours m s)
    (string/format "%dd %02dh %02dm %02ds" (div hours 24) (% hours 24) m s)))

(defn- count-use [app counter] (update-in app [:counters counter] |(inc (or $ 0))))

(defn start
  "Show the live line for a run starting at `now` (wall-clock ms)."
  [app now]
  (put app :working @{:since now :heard now :activity "Waiting" :download false :tokens 0
                      :streamed-chars 0 :streamed-usage 0 :labels @[] :calls 0 :total 0
                      :cache @{:input 0 :read 0 :write 0}}))

(defn- secs [from to] (max 0 (div (- to from) 1000)))

(defn stalled?
  "Whether run state `w` at `now` has been quiet past `quiet-after` with no cell running."
  [w now]
  (and (not= (w :activity) tool-activity) (>= (secs (w :heard) now) quiet-after)))

(defn- streamed-tokens [w]
  (+ (w :tokens) (max (w :streamed-usage) (math/round (/ (w :streamed-chars) 4)))))

(defn label
  "The line's text for run state `w` at `now`."
  [w now]
  (def stalled (stalled? w now))
  (def tokens (streamed-tokens w))
  (string/join
    [(cond stalled "Waiting on the model"
           (and (= (w :activity) tool-activity) (last (w :labels))) (string "Running " ((last (w :labels)) 1))
           (w :activity))
     (elapsed-text (secs (w :since) now))
     ;(if stalled [(string "quiet " (elapsed-text (secs (w :heard) now)))] [])
     ;(if (pos? tokens) [(string (if (w :download) "↓" "↑") " " (status/token-count tokens) " tokens")] [])]
    " · "))

(defn- cell-title
  # A running cell's title on the line: its first `bash` command when bash
  # makes up most of it, else its first line of code.
  [code]
  (def text (if-let [b (chat/bash-outline code)]
              (string "bash " (string/join (filter |(not (empty? $)) (string/split " " (string/replace-all "\n" " " (b :first)))) " "))
              (or (find |(not (empty? $)) (map string/trim (string/split "\n" code))) "")))
  (width/truncate (width/clean (if (empty? text) "eval" text)) tool-label-width))

(defn- content-chars [m]
  (sum (map |(if (index-of ($ :type) ["text" "thinking"])
                (count |(not= 0x80 (band $ 0xC0)) (or ($ :text) ($ :thinking) ""))
                0)
            (let [c (get m :content)] (if (indexed? c) c [])))))

(defn fold
  ```Fold one stream event's wire payload `d` into the live line at the
  app's :now-ms: any frame is the session heard (a stall a frame showed
  ends and counts); the reply's stream sets the activity and the tokens,
  a cell's start and end its title, the run's end the summary row.```
  [app d]
  (def now (get app :now-ms 0))
  (when (and (= (d :type) "agent_start") (nil? (app :working))) (start app now))
  (when-let [w (app :working)]
    (when (app :stall-shown)
      (put app :stall-shown nil)
      (count-use app :tui_stall_shown_count))
    (put w :heard now)
    (case (d :type)
      "message_update"
      (let [ae (get d :assistantMessageEvent {})
            activity (case (ae :type)
                       "thinking_start" "Thinking" "thinking_delta" "Thinking"
                       "text_start" "Writing" "text_delta" "Writing"
                       "toolcall_start" "Writing code" "toolcall_delta" "Writing code")]
        (when (= (ae :type) "start") (put w :streamed-chars 0) (put w :streamed-usage 0))
        (when activity (put w :activity activity) (put w :download true))
        (when-let [m (d :message)]
          (put w :streamed-chars (max (w :streamed-chars) (content-chars m)))
          (put w :streamed-usage (get-in m [:usage :output] 0))))
      "message_end"
      (when (= (get-in d [:message :role]) "assistant")
        (def u (get-in d [:message :usage] {}))
        (+= (w :tokens) (if (pos? (get u :output 0)) (u :output) (math/round (/ (w :streamed-chars) 4))))
        (put w :streamed-chars 0)
        (put w :streamed-usage 0)
        (+= (w :total) (get u :totalTokens 0))
        (def c (w :cache))
        (+= (c :input) (get u :input 0))
        (+= (c :read) (get u :cacheRead 0))
        (+= (c :write) (get u :cacheWrite 0)))
      "tool_execution_start"
      (do
        (def title (cell-title (string (get-in d [:args :code] ""))))
        (put w :labels (filter |(not= ($ 0) (d :toolCallId)) (w :labels)))
        (array/push (w :labels) [(d :toolCallId) title])
        (++ (w :calls))
        (put w :activity tool-activity)
        (put w :download false)
        (count-use app :tui_live_tool_timer_count))
      "tool_execution_end"
      (do
        (put w :labels (filter |(not= ($ 0) (d :toolCallId)) (w :labels)))
        (when (empty? (w :labels)) (put w :activity "Waiting") (put w :download false)))
      "agent_end"
      (let [c (w :cache)
            prompt (+ (c :input) (c :read) (c :write))
            hit (when (pos? prompt) (* 100 (/ (c :read) prompt)))
            calls (w :calls)]
        (chat/add (app :chat)
                  @{:kind :run-summary
                    :text (string "Worked for " (elapsed-text (secs (w :since) now)) " · " calls " tool call"
                                  (if (= calls 1) "" "s") " · " (status/token-count (w :total)) " tokens")
                    # A run that read nothing from the cache (or rounds to 0%) says nothing of it.
                    :cache-hit (when (and hit (>= (math/round hit) 1)) hit)})
        (count-use app :feature_summary_completed_count)
        (put app :working nil))
      nil))
  app)

(defn render
  ```The live line's rows for the app at `w` columns (none while no run
  works): a spacer and the spinner's row. Records in :stall-shown that the
  frame shows a stall, which the next frame heard counts.```
  [app w]
  (def run (app :working))
  (if (or (nil? run) (not (app :running)))
    []
    (let [now (get app :now-ms 0)
          stalled (stalled? run now)
          spins (get frames (if stalled "Waiting" (run :activity)) (frames :classic))
          spin (spins (% (math/floor (/ now 250)) (length spins)))
          row @[[" " nil] [spin :accent]
                [" " nil] [(label run now) :muted]]
          key (kb/hint (app :keymap) "app.input.clear")
          chip (when key [[(string " " key " ") :selected] ["  stop " :muted]])
          used (+ (width/line-width row) (if chip (width/line-width chip) 0))]
      (when stalled (put app :stall-shown true))
      (when (and chip (< used w))
        (array/push row [(string/repeat " " (- w used)) nil])
        (array/concat row chip))
      [@[] (width/truncate-line row w)])))
