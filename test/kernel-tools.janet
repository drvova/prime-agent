# Tools bound into the kernel tests' sessions.
(use ../src/dsl)
(import ../src/types :as types)

(def-tool where-am-i
  "The session's working directory."
  {:effect :read}
  []
  ((ctx :scope) :cwd))

(def-tool write-note
  "Pretend to write a note (a :write effect)."
  {:effect :write}
  [text :string &named path [:string "notes.txt"]]
  (string "wrote " (length text) " bytes to " (types/scope-path (ctx :scope) path)))
