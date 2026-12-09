# Per-model system-prompt additions: a TOML rule map from model selectors to
# markdown files. The shipped rules run before the user's
# <agent_dir>/model-prompts.toml rules; any problem in either layer disables
# every addition for the session and is reported, never blocking.

(import ./std/toml :as toml)
(import ./std/glob :as glob)
(import ./settings :as settings)

(def- layers-dir
  (let [f (dyn :current-file)
        abs (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))]
    (string (string/slice abs 0 (- (length abs) (length "/model_prompts.janet"))) "/prompts/layers")))

(def shipped-map
  "The shipped rule map's text."
  (slurp (string layers-dir "/model_prompts.toml")))

(def shipped-files
  "The shipped files a rule can name, by name; a user file of the same name overrides one."
  (tabseq [name :in ["bash-over-subprocess.md" "tool-use-enforcement.md" "execution-discipline.md"]]
    name (string (slurp (string layers-dir "/" name)))))

(def- default-files shipped-files)

(def user-map-name "model-prompts.toml")
(def- shipped-source "shipped model_prompts.toml")

(def error-custom-type
  "The custom type of the display-only row that reports a broken rule map."
  "model_prompt_error")

(defn- normalize-file
  "A rule's file name with `.` segments dropped, or nil when it leaves the agent dir."
  [name]
  (def parts (string/split "/" name))
  (unless (or (string/has-prefix? "/" name) (find |(= ".." $) parts))
    (string/join (filter |(not (or (= "." $) (= "" $))) parts) "/")))

(defn- parse-layer
  "The rules of one layer's text and the errors found, each naming `source`."
  [text source]
  (def errors @[])
  (def doc (try (toml/decode text) ([e] (array/push errors (string source ": " e)) nil)))
  (def rules @[])
  (when doc
    (each key (keys doc)
      (unless (= key "rule") (array/push errors (string/format "%s: unknown field %q, expected `rule`" source key))))
    (each rule (get doc "rule" [])
      (each key (keys rule)
        (unless (index-of key ["match" "files"])
          (array/push errors (string/format "%s: unknown field %q, expected `match` or `files`" source key))))
      (each field ["match" "files"]
        (unless (indexed? (get rule field))
          (array/push errors (string/format "%s: missing field `%s`" source field))))
      (when (and (indexed? (get rule "match")) (indexed? (get rule "files")))
        (def patterns @[])
        (each pattern (rule "match")
          (try (array/push patterns (glob/compile pattern :case-insensitive true :literal-separator true))
            ([e] (array/push errors (string/format "%s: pattern %q: %s" source pattern e)))))
        (def files @[])
        (each name (rule "files")
          (if-let [n (normalize-file name)]
            (array/push files n)
            (array/push errors (string/format "%s: file %q must be a relative path inside the agent directory" source name))))
        (array/push rules {:patterns patterns :files files}))))
  [rules errors])

(defn- segments
  "The selector's `/` segments, a trailing `:<thinking level>` stripped."
  [selector]
  (def colon (last (string/find-all ":" selector)))
  (def bare (if (and colon (index-of (string/slice selector (inc colon)) settings/thinking-levels))
              (string/slice selector 0 colon)
              selector))
  (string/split "/" bare))

(defn- applies? [rule segs]
  (some (fn [m] (some |(m (string/join (slice segs (- (length segs) $)) "/"))
                      (range 1 (inc (length segs)))))
        (rule :patterns)))

(defn- regular-file
  "The text of a regular file, nil when missing; raises for any other kind of file
  (opening a FIFO could wait forever for a writer)."
  [path]
  (when-let [st (os/stat path)]
    (unless (= :file (st :mode)) (error "expected a regular file"))
    (string (slurp path))))

(defn- real [path] (try (os/realpath path) ([_] nil)))

(defn resolve
  ```The additions for `selector` (nil: none apply, but both layers are still
  checked) from the rule maps under `agent-dir`. Returns {:extras text-or-nil
  :errors [msg ...]}; :extras is nil whenever there are errors. The shipped map
  and files can be replaced with :shipped-toml and :shipped-files.```
  [selector agent-dir &named shipped-toml shipped-files]
  (default shipped-toml shipped-map)
  (default shipped-files default-files)
  (def errors @[])
  (def [shipped-rules shipped-errors] (parse-layer shipped-toml shipped-source))
  (array/concat errors shipped-errors)
  (def user-path (string agent-dir "/" user-map-name))
  (def user-rules
    (match (protect (regular-file user-path))
      [true nil] @[]
      [true text] (let [[rules errs] (parse-layer text user-path)] (array/concat errors errs) rules)
      [false e] (do (array/push errors (string user-path ": " e)) @[])))
  (def contents @{})
  (def root (real agent-dir))
  (each [rules source] [[shipped-rules shipped-source] [user-rules user-path]]
    (each rule rules
      (each name (rule :files)
        (unless (contents name)
          (def file (string agent-dir "/" name))
          (match (protect
                   (when-let [resolved (real file)]
                     (unless (string/has-prefix? (string root "/") resolved)
                       (error "file resolves outside the agent directory"))
                     (regular-file resolved)))
            [true nil] (if-let [shipped (get shipped-files name)]
                         (put contents name shipped)
                         (array/push errors (string/format "%s: missing file %q" source name)))
            [true text] (put contents name text)
            [false e] (array/push errors (string source ": " file ": " e)))))))
  (if (empty? errors)
    (let [segs (and selector (segments selector))
          included @[]]
      (when segs
        (each rule (array/concat @[] shipped-rules user-rules)
          (when (applies? rule segs)
            (each name (rule :files)
              (unless (index-of name included) (array/push included name))))))
      (def parts (filter |(not (empty? $)) (map |(string/trim (contents $)) included)))
      {:extras (unless (empty? parts) (string/join parts "\n\n")) :errors []})
    {:extras nil :errors (tuple ;errors)}))

(defn error-text
  "The `[model-prompt-error]` notice for a broken rule map's errors."
  [errors]
  (string "[model-prompt-error]\n\nPer-model system prompt additions were not applied:\n"
          (string/join (map |(string "- " $) errors) "\n")))
