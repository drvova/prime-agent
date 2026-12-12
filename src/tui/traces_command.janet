# /traces (pa-tui session_ui/share.rs): trace sharing's status, consent,
# preview, uploads and login, answered by the daemon's `session.traces`
# (src/runtime/traces_commands.janet); the chat shows its text.

(import ./commands :as commands)

(commands/define "traces"
                 {:usage "/traces [status|on|off|preview|upload|upload-all|cancel|login [key]]"
                  :doc "share this session's trace with Prime Agent Traces"
                  :to (fn [_ rest] {:method "session.traces" :params {:command rest}})
                  :render |($ :text)})
