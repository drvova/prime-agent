# The terminal attention signal (pa-tui `terminal_attention.rs`). A run that
# ends, or a kernel question that opens, while the terminal is unfocused
# raises the signal the user chose (`terminal.notifyOnTurnEnd`: "off",
# "bell" or "notification", an OSC 9 desktop notification with a fixed text,
# never session content). The kernel's user ping (`agent-send to: "user"`, a
# `notify` event marked `ping`; the engine's other notices are rows only)
# raises one whatever the focus: OSC 9 with its text where
# `terminal.showTerminalProgress` is on, else the bell.
#
# Focus is what the terminal reports (mode ?1004: CSI I and CSI O, decoded
# by src/tui/keys.janet as {:focus bool}); the mode is asked for only while
# the setting wants a signal. A terminal that never reports focus reads as
# focused, so it is never signalled. Every signal rides the next frame's
# write (the [:terminal bytes] effect), never a write of its own.

(def enable-focus-reports "\e[?1004h")
(def disable-focus-reports "\e[?1004l")

(def bell "\a")

(defn notification
  "An OSC 9 desktop notification of `text`, its control characters dropped so it cannot end the sequence early."
  [text]
  (string "\e]9;" (string/join (map string/from-bytes (filter |(and (>= $ 32) (not= $ 127)) text))) "\a"))

(defn waiting-signal
  ```The bytes for the agent stopping for the user (`reason` :turn-end or
  :question) under setting `signal` ("off" "bell" "notification"; anything
  else reads as off): nil while the terminal is focused.```
  [reason signal focused]
  (unless focused
    (case signal
      "bell" bell
      "notification" (notification (if (= reason :question)
                                     "Prime Agent is waiting for your answer"
                                     "Prime Agent finished its turn"))
      nil)))

(defn ping-signal
  "The bytes for a kernel ping with `text`: OSC 9 when `indicators` (showTerminalProgress), else the bell."
  [text indicators]
  (if indicators (notification text) bell))

(defn on-event
  ```The signal stream event `d` raises for `app` (its :focused, its
  launch's terminal settings): queued as a [:terminal bytes] effect, with
  its `tui unfocused signal` telemetry when the agent stopped for the user.```
  [app d]
  (def term (get-in app [:info :terminal] {}))
  (def setting (get term :notifyOnTurnEnd "off"))
  # A run's end (agent_end) is the turn the user waits for.
  (def reason (case (d :type) "agent_end" :turn-end "question_open" :question nil))
  (cond
    reason
    (when-let [bytes (waiting-signal reason setting (get app :focused true))]
      (array/push (app :effects) [:terminal bytes])
      (array/push (app :effects) [:track "tui unfocused signal" {:reason (if (= reason :question) "question" "turn_end")
                                                                  :mode setting}]))
    (and (= (d :type) "notify") (d :ping))
    (array/push (app :effects) [:terminal (ping-signal (or (d :text) "") (get term :showTerminalProgress false))])))
