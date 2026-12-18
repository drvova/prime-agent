# An extension cell contributing one model tool (omp/CELLS.md). Copy it to
# ~/.omp/agent/extensions/ or <project>/.omp/extensions/, or run omp -e this-file.
#
# The tool's :worker source runs in the session's sandboxed eval worker with `args`
# bound, so fs-read is checked by the session's native policy (access, trust gate)
# exactly as the model's own reads are.
(defcell :word-count
  :version "1.0.0"
  :description "Counts the lines, words and bytes of a file"
  :tools [{:name "word_count"
           :description "Count the lines, words and bytes of a file in the working directory."
           :params [[:path :string true "file path, relative to the working directory"]]
           :worker ``
             (def text (fs-read (args :path)))
             (def words (filter |(not (empty? $)) (string/split " " (string/replace-all "\n" " " text))))
             (string/format "%s: %d lines, %d words, %d bytes" (args :path)
                            (length (string/find-all "\n" text)) (length words) (length text))``}])
