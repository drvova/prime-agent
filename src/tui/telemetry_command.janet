# /telemetry [status|on|off] (pa-tui `session_ui/commands.rs`, pa-core
# `session_engine/telemetry/status.rs`): what decides whether telemetry is
# on, or the switch saved in the global settings with the status after it,
# the same text `prime-agent telemetry` prints (src/cli/telemetry_switch.janet),
# read and written off the paint path. The running telemetry client reads
# the switch again before its next send.

(import ./commands :as commands)
(import ./screens :as screens)
(import ../cli/telemetry_switch :as telemetry-switch)

(commands/define "telemetry"
  {:usage "/telemetry [status|on|off]" :doc "whether telemetry is on and why, or turn it on or off"
   :to (fn [args _]
         (def choice (string/ascii-lower (string/join args " ")))
         (def choice (if (empty? choice) "status" choice))
         (if (index-of choice ["status" "on" "off"])
           {:local (fn [app]
                     (screens/work app |(telemetry-switch/answer choice ($ :agent-dir) ($ :cwd) (or ($ :env) {}))
                                   (fn [app [ok text]] (screens/notice app (string text) (if ok :text :error)))))}
           {:error "Usage: /telemetry [status|on|off]"}))})
