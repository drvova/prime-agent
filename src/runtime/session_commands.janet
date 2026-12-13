# The commands a session's resources add to a client's slash commands
# (pa-core `ResourceReload::connection_commands`, served as pa-runtime's
# `session.commands`): each prompt template as `/<name>` and each skill as
# `/skill:<name>`. The session expands both when a prompt names one
# (src/session.janet `turn`); a client lists them to complete and to send.
#
#   session.commands {id}   {:commands [{:name :source "prompt"|"skill"
#                                        :description}]}
#
# And an open session's system prompt as its next request sends it
# (pa-runtime's `session.system_prompt`, the old `get_system_prompt`):
#
#   session.system_prompt {id}   {:systemPrompt}

(import ./entries :as entries)

(defn- open-session [rt p]
  (def id (or (p :id) (error "missing parameter id")))
  (or (get (entries/live rt id) :session) (errorf "no open session %s" id)))

(def methods
  {"session.system_prompt" (fn [rt conn p] {:systemPrompt ((open-session rt p) :system)})
   "session.commands"
   (fn [rt conn p]
     (def s (open-session rt p))
     {:commands [;(map |{:name ($ :name) :source "prompt" :description ($ :description)}
                       (get s :prompt-templates []))
                 ;(map |{:name (string "skill:" ($ :name)) :source "skill" :description ($ :description)}
                       (get s :disk-skills []))]})})
