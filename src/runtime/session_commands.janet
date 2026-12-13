# The commands a session's resources add to a client's slash commands
# (pa-core `ResourceReload::connection_commands`, served as pa-runtime's
# `session.commands`): each prompt template as `/<name>` and each skill as
# `/skill:<name>`. The session expands both when a prompt names one
# (src/session.janet `turn`); a client lists them to complete and to send.
#
#   session.commands {id}   {:commands [{:name :source "prompt"|"skill"
#                                        :description}]}

(import ./entries :as entries)

(def methods
  {"session.commands"
   (fn [rt conn p]
     (def id (or (p :id) (error "missing parameter id")))
     (def s (or (get (entries/live rt id) :session) (errorf "no open session %s" id)))
     {:commands [;(map |{:name ($ :name) :source "prompt" :description ($ :description)}
                       (get s :prompt-templates []))
                 ;(map |{:name (string "skill:" ($ :name)) :source "skill" :description ($ :description)}
                       (get s :disk-skills []))]})})
