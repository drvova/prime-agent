# The daemon's live sessions from the window (pa-tui `session_ui/commands.rs`
# client-local commands, `sessions_fork.rs` `refresh_list`, `switch_to`):
# `/list` opens the info panel over the sessions this daemon holds open
# (`sessions.summaries {open: true}`), most recently active first and
# numbered, the window's own marked `*`; `/switch <n|id>` follows the n-th
# row of the last /list (else the id as typed); `/exit` leaves as /quit
# does (the session keeps running in the daemon).

(import ./commands :as commands)
(import ./screens :as screens)

(defn sorted-rows
  ```Session rows most recently active first (`lastActivityAt`, else
  `modified`, else `created`), rows with none last in their order, so
  `/switch <n>` names the row /list showed.```
  [rows]
  (defn when-of [r] (string (or (r :lastActivityAt) (r :modified) (r :created) "")))
  (def dated (filter |(not (empty? (when-of $))) rows))
  (def undated (filter |(empty? (when-of $)) rows))
  [;(sort (array ;dated) |(> (when-of $0) (when-of $1))) ;undated])

(defn list-rows
  "The /list panel's rows for session `rows` (sorted-rows) with `current` the window's session id."
  [rows current]
  @[[["live sessions:" nil]]
    ;(if (empty? rows) [[["  (none)" nil]]] [])
    ;(seq [[i r] :pairs rows]
       [[(string/format "%s %d. %s (%s) %s %s" (if (= (r :id) current) "*" " ") (inc i)
                        (or (r :sessionName) (r :sessionId) "") (r :id) (or (r :activity) "idle") (or (r :cwd) ""))
         nil]])
    [["switch with /switch <n|id>" nil]]])

(defn target
  "The session id `/switch <arg>` names: the 1-based row of the last /list, else `arg` itself."
  [rows arg]
  (def n (scan-number arg))
  (or (when (and (int? n) (pos? n)) (get-in rows [(dec n) :id])) arg))

(commands/define "list"
  {:usage "/list" :doc "the sessions the daemon holds open"
   :to (fn [args _]
         (if (empty? args)
           {:local (fn [app]
                     (screens/call app "sessions.summaries" {:open true}
                                   (fn [app ok r]
                                     (if-not ok
                                       (screens/notice app (string "error: " r) :error)
                                       (let [rows (sorted-rows (r :sessions))]
                                         (put app :list-rows rows)
                                         (screens/open app "info" {:title "Sessions" :rows (list-rows rows (app :sid))}))))))}
           {:error "Usage: /list"}))})

(commands/define "switch"
  {:usage "/switch <n|id>" :doc "follow a session from /list"
   :to (fn [args _]
         (if (= 1 (length args))
           {:local (fn [app]
                     (def id (target (get app :list-rows []) (first args)))
                     (if (= id (app :sid))
                       (screens/notice app "already attached to that session")
                       # Said in the switched-to session's chat, which the attach starts over.
                       (do (put app :switch-notices @[[(string "switched to session " id) :text]])
                         (screens/switch-to app id))))}
           {:error "usage: /switch <n|id> (run /list first)"}))})

(commands/define "exit" {:usage "/exit" :doc "detach and exit (the session keeps running in the daemon)"
                         :to (fn [args _] (if (empty? args) {:local :quit} {:error "Usage: /exit"}))})
