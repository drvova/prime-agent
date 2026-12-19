# Markdown frontmatter, as OMP reads it for skills, slash commands, prompt templates and
# rule files (pi-utils frontmatter.ts): a leading `---` block of YAML (agent/yaml.janet),
# then the body. Keys are normalized as OMP does (kebab-case to camelCase, recursively:
# argument-hint -> :argumentHint). When the block is not YAML this reader accepts, each
# `key: value` line is read on its own and a value that does not parse stays the raw
# string, like OMP's warn-level fallback.

(defn- camel-key [k]
  (def parts (string/split "-" k))
  (keyword (string/join (map (fn [i p] (if (zero? i) p (string (string/ascii-upper (string/slice p 0 1))
                                                                (string/slice p 1))))
                             (range (length parts)) parts))))

(defn- camelized [v]
  (cond
    (dictionary? v) (tabseq [[k x] :pairs v] (camel-key (string k)) (camelized x))
    (indexed? v) (map camelized v)
    v))

(defn- line-fallback [metadata]
  (def out @{})
  (each line (string/split "\n" metadata)
    (when-let [[k raw] (peg/match '(* (<- (some (+ :w "_" "-"))) ":" (any :s) (<- (any 1)) -1) line)]
      (def raw (string/trim raw))
      (def parsed (unless (empty? raw) (try (yaml-parse raw) ([_] nil))))
      (put out k (if (or (indexed? parsed) (and parsed (not (dictionary? parsed)))) parsed raw))))
  out)

# {:frontmatter table :body string}; without a frontmatter block the whole text is the
# body. Line endings are normalized; the body is trimmed as OMP trims it.
(defn parse-frontmatter [content]
  (def text (string/replace-all "\r" "\n" (string/replace-all "\r\n" "\n" content)))
  (def end (and (string/has-prefix? "---" text) (string/find "\n---" text 3)))
  (if end
    (let [metadata (string/slice text (min (length text) 4) end)
          loaded (try (yaml-parse metadata) ([_] (line-fallback metadata)))]
      {:frontmatter (if (dictionary? loaded) (camelized loaded) @{})
       :body (string/trim (string/slice text (min (length text) (+ end 4))))})
    {:frontmatter @{} :body text}))
