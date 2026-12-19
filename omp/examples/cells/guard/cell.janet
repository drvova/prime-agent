# An extension cell with a hook, a command and settings (omp/CELLS.md): OMP's quick-start
# safety extension. The :tool hook sees every tool call before it runs (OMP's tool_call)
# and answers a refusal instead of calling next for a bash command matching a blocked
# pattern. /guard reports what it blocked.
#
# Settings, in ~/.omp/agent/config.yml (or the project's .omp/config.yml):
#   cells:
#     guard:
#       patterns: ["rm -rf", "git push --force"]

(def- state @{:patterns ["rm -rf"] :blocked @[]})

(defn- blocked-pattern [call]
  (when (= "bash" (call :name))
    (def command (string (get-in call [:arguments :command] "")))
    (find |(string/find $ command) (state :patterns))))

(defcell :guard
  :version "1.0.0"
  :description "Refuses bash commands matching blocked patterns"
  :settings [[:patterns :array false "substrings of bash commands to refuse (default: rm -rf)"]]
  :start (fn [_ settings]
           (when-let [patterns (settings :patterns)] (put state :patterns patterns)))
  :hooks {:tool (fn [next call]
                  (if-let [pattern (blocked-pattern call)]
                    (do (array/push (state :blocked) (get-in call [:arguments :command]))
                      {:role :tool-result :id (call :id) :name (call :name) :error true
                       :content [{:type :text :text (string "Blocked by the guard cell: the command contains \"" pattern "\"")}]})
                    (next call)))}
  :commands [{:name "guard" :description "Show the guard's patterns and what it blocked"
              :run (fn [_ _]
                     (string "Blocking: " (string/join (state :patterns) ", ")
                             "\nBlocked this run: " (length (state :blocked))
                             ;(map |(string "\n  " $) (state :blocked))))}])
