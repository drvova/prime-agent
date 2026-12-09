# /autonomous (pa-core session_commands `execute_autonomous`): turn the
# session's autonomous run on with its budget flags, off, or show its status.
# The daemon applies it (`session.autonomous`) and keeps the
# `autonomous_status` row it answers in the transcript; the chat shows its text.

(import ./commands :as commands)

(commands/define "autonomous"
                 {:usage "/autonomous [on [flags]|off|status]"
                  :doc "keep working until the gates pass or a budget runs out"
                  :to (fn [_ rest] {:method "session.autonomous" :params {:args rest}})
                  :render |($ :text)})
