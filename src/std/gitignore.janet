# Gitignore pattern matching: the rules a .gitignore, .ignore or .fdignore
# line states, over paths relative to one root. The last rule that matches a
# path decides; `!` negates; a trailing `/` matches directories only; a
# pattern with a `/` before its end is anchored at the root, one without
# matches a name at any depth; `**` spans directories.

(import ./glob :as glob)

(defn rule
  "A compiled rule from one ignore-file line, or nil for a blank or comment line."
  [line]
  (def trimmed (string/trim line))
  (unless (or (empty? trimmed) (string/has-prefix? "#" trimmed))
    (var p (string/trimr line))
    (def negated (string/has-prefix? "!" p))
    (when negated (set p (string/slice p 1)))
    (when (string/has-prefix? `\` p) (set p (string/slice p 1)))
    (def dir-only (string/has-suffix? "/" p))
    (when dir-only (set p (string/slice p 0 -2)))
    (def anchored (truthy? (string/find "/" p)))
    (when (string/has-prefix? "/" p) (set p (string/slice p 1)))
    (def m (glob/compile (if anchored p (string "**/" p)) :literal-separator true))
    # A rule also covers everything below a directory it matches.
    (def below (glob/compile (string (if anchored p (string "**/" p)) "/**") :literal-separator true))
    {:negated negated :dir-only dir-only :match m :below below}))

(defn ignored?
  "Whether `rules` (in file order) ignore the root-relative `path`."
  [rules path is-dir]
  (def p (string/trimr path "/"))
  (var verdict false)
  (each r rules
    (when (or (and ((r :match) p) (or is-dir (not (r :dir-only))))
              ((r :below) p))
      (set verdict (not (r :negated)))))
  verdict)
