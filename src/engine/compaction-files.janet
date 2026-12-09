# The files a compaction reads again (pa-core session_engine/compaction_files).
# The summary keeps a file's path, not its content, so the first edit after a
# compaction used to need another read. After a compaction the session
# appends one hidden `compaction_recent_files` row with fresh views of the
# files its cells read, wrote or edited last before the cut, read from disk
# at that moment, so a file changed since shows as it is now. The row comes
# after the summary, so it adds to the post-compaction context and rewrites
# nothing already sent; an older row leaves the context.
#
# A cell names its files as literal paths in `fs-read`, `fs-write` and
# `fs-edit` calls; within one cell the writes count as later than the reads.

(import ./compaction-carry :as carry)

(def custom-type "The row's custom type." "compaction_recent_files")
(def max-files "The most files read again." 4)
(def- max-file-tokens 5000)
(def- file-window-divisor 40)

(defn budget-tokens
  "The most tokens the re-read files take in all in a `window`-token session."
  [window]
  (* max-files (min max-file-tokens (math/floor (/ (carry/sizing-window window) file-window-divisor)))))

(defn- cell-files
  "The literal paths one cell's code reads and writes: [reads writes], each in order."
  [code]
  (def reads @[])
  (def writes @[])
  (defn walk [form]
    (when (and (indexed? form) (not (empty? form)))
      (def [head target] [(form 0) (get form 1)])
      (when (string? target)
        (case head
          'fs-read (array/push reads target)
          'fs-write (array/push writes target)
          'fs-edit (array/push writes target)))
      (each f form (walk f))))
  (def p (parser/new))
  (parser/consume p code)
  # Code that does not parse names nothing beyond the forms before its error.
  (unless (= :error (parser/status p)) (parser/eof p))
  (while (parser/has-more p) (walk (parser/produce p)))
  [reads writes])

(defn recent-paths
  ```The paths (as the cells wrote them) the cells of `before` read or edited
  last, newest first, at most `max-files`, without those a cell of `kept`
  (the conversation after the cut) reads.```
  [before kept]
  (def code (fn [msgs] (mapcat |(map |($ :code) (get $ :calls [])) (filter |(= ($ :role) :assistant) msgs))))
  (def in-tail (tabseq [c :in (code kept) p :in ((cell-files c) 0)] p true))
  (def paths @[])
  (each c (reverse (code before))
    (def [reads writes] (cell-files c))
    (each p [;(reverse writes) ;(reverse reads)]
      (when (and (< (length paths) max-files) (not (in-tail p)) (not (index-of p paths)))
        (array/push paths p))))
  paths)

(defn row-text
  ```The row's text for `paths` read under `cwd`, each view at most a
  max-files-th of the budget for a `window`-token model; nil when there are
  no paths.```
  [paths cwd window]
  (unless (empty? paths)
    (def max-chars (* 4 (math/floor (/ (budget-tokens window) max-files))))
    (def views @[])
    (def notes @[])
    (each p paths
      (def full (if (string/has-prefix? "/" p) p (string cwd "/" p)))
      (def [ok text] (protect (string (slurp full))))
      (cond
        (not ok) (array/push notes (string "- " p ": not read again (" (if (os/stat full) "unreadable" "no such file") ")."))
        (> (length text) max-chars)
        (array/push notes (string "- " p ": " (length (string/split "\n" (string/trimr text "\n"))) " lines, about "
                                  (math/floor (/ (length text) 4)) " tokens, too large to show here; `(fs-read \"" p "\")` it again when you need it."))
        (array/push views (string "== " p "\n" text))))
    (string "[recent-files]\n\nThe files your eval cells read or edited last before the compaction, newest first, read again from disk after it. They are current while a file stays as shown here."
            (string/join (map |(string "\n\n" $) views))
            (if (empty? notes) "" (string "\n\n" (string/join notes "\n"))))))
