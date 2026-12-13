# The external-editor handoff (pa-tui `external_editor.rs`):
# `app.editor.external` (Ctrl+G) hands the terminal to `$VISUAL`/`$EDITOR`
# on a temp file seeded with the draft and takes the saved text back.

# This process's drafts: a random tag and a counter, so two drafts (of this
# process or another) never share a name. The tag is drawn at the first
# draft, never as the module loads: a module's top level is the launch
# image's (src/launch_image.janet), shared by every process that loads it.
(var- tag nil)
(var- drafts 0)

(defn command
  ```The editor command in launch environment `env`: $VISUAL, falling through
  to $EDITOR when unset or empty; nil when neither names one.```
  [env]
  (defn configured [name] (let [v (get env name)] (when (and v (not (empty? v))) v)))
  (or (configured "VISUAL") (configured "EDITOR")))

(defn edit
  ```Run editor `cmd` (split on spaces: the program, then its arguments, the
  draft's path last) on a new owner-only temp file holding `text`, with the
  terminal it inherits. Returns the saved text without one trailing newline,
  or nil when the editor exits non-zero (the draft is kept). The temp file
  is created exclusively, never over an existing path, and removed after.```
  [cmd text &named tmpdir env]
  (unless tag (set tag (string/join (map |(string/format "%02x" $) (os/cryptorand 4)))))
  (++ drafts)
  (def path (string (or tmpdir (os/getenv "TMPDIR") "/tmp") "/prime-agent-editor-" tag "-" drafts ".md"))
  (def f (os/open path :wce 8r600))
  (defer (os/rm path)
    (defer (:close f) (:write f text))
    (def argv [;(filter |(not (empty? $)) (string/split " " cmd)) path])
    (def code (if env (os/execute argv :pe env) (os/execute argv :p)))
    (when (zero? code)
      (def saved (slurp path))
      (string (if (string/has-suffix? "\n" saved) (string/slice saved 0 -2) saved)))))
