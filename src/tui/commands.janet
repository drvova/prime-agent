# The slash-command table (pa-tui `chat_slash.rs`, `info_commands`): every
# `/name` the editor accepts, what it does and how its answer shows. One
# table: /help, autocomplete and the dispatch all read it, and another
# module adds a command with `define`.
#
# A command's :to turns its arguments into an action:
#   {:method m :params p}  a daemon call (the session id is added); :render
#                          turns its answer into the text the chat shows
#   {:local kw}            handled by the app (:quit)
#   {:screen name :arg a}  opens a registered screen (src/tui/screens.janet)
#   {:error text}          a usage error shown in the chat

(def registry
  "The commands, in the order /help lists them: name -> spec."
  @{})

(def order "Command names in definition order." @[])

(defn define
  ```Add or replace command `name`: `spec` is {:usage :doc :to (fn [args
  rest] action) :render (fn [answer] text)}.```
  [name spec]
  (unless (registry name) (array/push order name))
  (put registry name (merge {:name name} spec)))

(defn- need [name args what]
  (when (empty? args) {:error (string "/" name " needs " what)}))

(define "help" {:usage "/help" :doc "list the commands and keys" :to (fn [_ _] {:screen "help"})})
(define "quit" {:usage "/quit" :doc "leave (the session keeps running in the daemon)" :to (fn [_ _] {:local :quit})})
(define "model" {:usage "/model <id>" :doc "switch this session's model"
                 :to (fn [args _] (or (need "model" args "a model id")
                                      {:method "session.set_model" :params {:model (first args)}}))
                 :render |(string "model: " $)})
(define "fork" {:usage "/fork" :doc "continue in a copy of this session"
                :to (fn [_ _] {:method "session.fork" :params {}})
                :render |(string "now in " ($ :id))})
(define "agents" {:usage "/agents" :doc "this session's sub-agents"
                  :to (fn [_ _] {:method "session.children" :params {}})
                  :render |(if (empty? $) "no sub-agents"
                             (string/join (map |(string/format "  %s  %s  %s" ($ :id) ($ :status) (or ($ :name) "")) $) "\n"))})
(define "usage" {:usage "/usage" :doc "tokens used and their cost"
                 :to (fn [_ _] {:method "session.usage" :params {}})
                 :render |(string/format "%d in, %d out on %s ($%.4f)" (get $ :input 0) (get $ :output 0) ($ :model) (get $ :cost 0))})
(define "compact" {:usage "/compact [focus]" :doc "summarize the older conversation now"
                   :to (fn [args rest] {:method "session.compact" :params (if (empty? args) {} {:focus rest})})
                   :render |(string "compacted " (get $ :replaced 0) " messages")})
(define "checkpoints" {:usage "/checkpoints" :doc "workspace checkpoints, newest first"
                       :to (fn [_ _] {:method "session.checkpoints" :params {}})
                       :render |(if (empty? $) "no checkpoints"
                                  (string/join (map |(string/format "  %s  %s" (string/slice ($ :id) 0 12) ($ :label)) $) "\n"))})
(define "restore" {:usage "/restore <id>" :doc "put the workspace back as a checkpoint recorded it"
                   :to (fn [args _] (or (need "restore" args "a checkpoint id")
                                        {:method "session.restore" :params {:checkpoint (first args)}}))
                   :render |(string/format "restored %d files, removed %d; /restore %s undoes it"
                                           ($ :restored) (length ($ :removed)) (string/slice ($ :undo) 0 12))})
(define "abort" {:usage "/abort" :doc "stop the running turn"
                 :to (fn [_ _] {:method "session.abort" :params {}})
                 :render (fn [_] "aborted")})

(defn parse
  ```Read a line as a slash command: nil when it is not one, else the
  command's action with its :name, or {:error text}.```
  [text]
  (when (string/has-prefix? "/" text)
    (def [name & args] (filter |(not= $ "") (string/split " " (string/slice text 1))))
    (if-let [spec (registry name)]
      (let [action ((spec :to) args (string/join args " "))]
        (if (action :error) action (table/to-struct (merge action {:name name}))))
      {:error (string "unknown command /" (or name "") "; /help lists them")})))

(defn render-answer
  "The text command `name`'s answer shows."
  [name answer]
  (if-let [r (get-in registry [name :render])] (r answer) (string/format "%q" answer)))

(defn help-text "The commands as /help lists them." []
  (string/join (map |(string/format "  %-18s %s" (get-in registry [$ :usage]) (get-in registry [$ :doc])) order) "\n"))
