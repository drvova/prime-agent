# /session (pa-tui `info_commands.rs` `session_info_rows`): the session's
# name, file and id and its message counts (the daemon's `session.stats`,
# src/runtime/session_exports.janet) in the info panel.

(import ./commands :as commands)
(import ./screens :as screens)

(defn rows
  ```The /session panel's rows for `stats` (session.stats) and the session's
  `name` (nil leaves out the Name row); a session kept nowhere is In-memory.```
  [stats name]
  (def file (let [f (stats :sessionFile)] (if (or (nil? f) (empty? f)) "In-memory" f)))
  @[[["Session Info" nil]] []
    ;(if (and name (not (empty? name))) [[["Name:" :dim] [(string " " name) nil]]] [])
    [["File:" :dim] [(string " " file) nil]]
    [["ID:" :dim] [(string " " (stats :sessionId)) nil]]
    []
    [["Messages" nil]]
    ;(seq [[label field] :in [["User:" :userMessages] ["Assistant:" :assistantMessages] ["Tool Calls:" :toolCalls]
                              ["Tool Results:" :toolResults] ["Total:" :totalMessages]]]
       [[label :dim] [(string " " (get stats field 0)) nil]])
    []
    [["Use /context for token, cost, and context usage." :dim]]])

(commands/define "session"
  {:usage "/session" :doc "this session's file, id and message counts"
   :to (fn [args _]
         (if (empty? args)
           {:local (fn [app]
                     (screens/call app "session.stats" {}
                                   (fn [app ok r]
                                     (if ok
                                       (screens/open app "info" {:rows (rows r (get-in app [:status :name]))})
                                       (screens/notice app (string "error: " r) :error)))))}
           {:error "Usage: /session"}))})
