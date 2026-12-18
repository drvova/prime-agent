# OMP's structural search and rewrite tools, ast_grep and ast_edit (oh-my-pi, MIT:
# packages/coding-agent/src/tools/ast-grep.ts, ast-edit.ts, crates/ast): one contract each,
# registered beside the other OMP tools (agent/omp-tools.janet) and run the same way, as
# cell functions (tool/ast_grep, tool/ast_edit) in the sandboxed session. Parsing and
# matching are native (treesitter.odin, the "ast" capability under the session's policy);
# here are the targets, paging, rewrite templates and OMP's output texts.
#
# io adds :ast (fn [path globs excludes flags lang patterns limit]) -> the capability's
# decoded reply {:files [{:path :lang :tag :matches [..]}] :searched n :limit b :missing [..]
# :warnings [..]}; a match is {:p pattern :s :e bytes :sl :sc :el :ec :text :vars [[name [s e
# text]]] :multi [[name [[s e text]..]]]}.

(def- ast-page 50)
(def- parse-errors-limit 20)
(def- max-ast-files 1000)

(defn- remember [io path tag]
  (when-let [tags (io :tags)]
    (unless (tags path) (put tags path @{}))
    (put (tags path) tag true)))

(defn- plural [n noun] (string n " " noun (if (= n 1) "" "s")))

(defn- parse-issues
  "OMP's formatParseErrors over the deduplicated warnings, at most 20 shown."
  [warnings]
  (def seen @{})
  (def unique (filter |(unless (seen $) (put seen $ true)) warnings))
  (unless (empty? unique)
    (def shown (take parse-errors-limit unique))
    (string/join [(if (> (length unique) (length shown))
                    (string "Parse issues (" (length shown) " / " (length unique) "):")
                    "Parse issues:")
                  ;(map |(string "- " $) shown)]
                 "\n")))

(defn- grammar-note [missing]
  (unless (empty? missing)
    (string "Skipped " (string/join missing ", ")
            " files: no tree-sitter grammar is installed (OMP_GRAMMAR_PATH); results exclude them.")))

(defn- run-targets
  "The capability over each target of a `;`-separated path list, merged: files in path
  order (a file met twice kept once), counts, warnings and missing grammars."
  [io path lang patterns limit]
  (def {:targets targets :excludes excludes} (omp-path-entries path))
  # node_modules is entered only when a glob names it (crates/natives discover).
  (def excludes (if (some |(some (fn [g] (string/find "node_modules" g)) ($ :globs)) targets)
                  excludes [;excludes "**/node_modules"]))
  (def files @{})
  (def warnings @[])
  (def missing @{})
  (var searched 0)
  (var limited false)
  (each {:base base :globs globs} targets
    (def reply (try ((io :ast) base (string/join globs "\n") (string/join excludes "\n") "hg" (or lang "")
                     (string/join patterns "\0") (or limit 0))
                 ([err] (if (= err "no such file or directory") (errorf "Path not found: %s" base) (error err)))))
    (+= searched (reply :searched))
    (when (reply :limit) (set limited true))
    (array/concat warnings (reply :warnings))
    (each name (reply :missing) (put missing name true))
    (each f (reply :files) (unless (files (f :path)) (put files (f :path) f))))
  {:targets targets :files (map files (sort (keys files))) :searched searched :limit limited
   :warnings warnings :missing (sort (keys missing))})

(defn- grouped?
  "Whether results are shown under file headers: several targets, a glob or a directory."
  [io targets]
  (or (> (length targets) 1)
      (not (empty? (get-in targets [0 :globs])))
      (truthy? (get (try ((io :lines) (get-in targets [0 :base]) 1 0) ([_] nil)) :dir))))

(defn- grouped-output
  "formatGroupedFiles: `# dir/` headers, one # per level, files with their sections."
  [paths section]
  (def out @[])
  (each [kind depth name key] (omp-tree-events paths)
    (when (and (not (empty? out)) (or (zero? depth) (= kind :dir))) (array/push out ""))
    (def hashes (string/repeat "#" (+ depth 1)))
    (if (= kind :dir)
      (array/push out (string hashes " " name "/"))
      (let [[suffix rows] (section key)]
        (array/push out (string hashes " " name suffix))
        (array/concat out rows))))
  out)

# ---------------------------------------------------------------------------
# ast_grep (ast-grep.ts)

(defn- match-order [a b]
  (def keys [:sl :sc :el :ec :s :e])
  (cond
    (not= (a :path) (b :path)) (< (a :path) (b :path))
    (do
      (var result false)
      (each k keys
        (when (not= (a k) (b k)) (set result (< (a k) (b k))) (break)))
      result)))

(defn- meta-line [m]
  (def pairs (array/concat
               (seq [[name [_ _ text]] :in (m :vars)] [name text])
               (seq [[name nodes] :in (m :multi)] [name (string "[" (string/join (map |($ 2) nodes) ", ") "]")])))
  (unless (empty? pairs)
    (string "  meta: " (string/join (map |(string ($ 0) "=" ($ 1)) (sort-by first pairs)) ", "))))

(defn omp-ast-grep [args io]
  (def pattern (string/trim (args :pat)))
  (when (empty? pattern) (error "`pat` must be a non-empty pattern"))
  (def skip (math/floor (or (args :skip) 0)))
  (when (neg? skip) (error "skip must be a non-negative number"))
  (def tagged (= :hashline (dyn :omp-edit-mode :replace)))
  (def result (run-targets io (args :path) (args :lang) [pattern] nil))
  (def all (sort (seq [f :in (result :files) m :in (f :matches)] (merge m {:path (f :path) :tag (f :tag)}))
                 match-order))
  (def page (slice all (min skip (length all)) (min (length all) (+ skip ast-page))))
  (def limit-reached (or (result :limit) (> (- (length all) skip) ast-page)))
  (def notes (filter identity [(parse-issues (result :warnings)) (grammar-note (result :missing))]))
  (if (empty? page)
    (string/join [(if (empty? (result :warnings)) "No matches found"
                    "No matches found. Parse issues mean the query may be mis-scoped; narrow `path` before concluding absence.")
                  ;notes]
                 "\n")
    (let [by-file @{}
          order @[]]
      (each m page
        (unless (by-file (m :path)) (put by-file (m :path) @[]) (array/push order (m :path)))
        (array/push (by-file (m :path)) m))
      (defn rows [path]
        (def out @[])
        (each m (by-file path)
          (eachp [i line] (string/split "\n" (m :text))
            (array/push out (string (if (zero? i) "*" " ") (+ (m :sl) i) (if tagged ":" "|") line)))
          (when-let [meta (meta-line m)] (array/push out meta)))
        out)
      (defn tag-of [path] (when tagged (let [t ((first (by-file path)) :tag)] (remember io path t) t)))
      (def body
        (if (grouped? io (result :targets))
          (grouped-output order (fn [path] [(if-let [t (tag-of path)] (string "#" t) "") (rows path)]))
          (let [out @[]]
            (each path order
              (unless (empty? out) (array/push out ""))
              (when-let [t (tag-of path)] (array/push out (string "[" path "#" t "]")))
              (array/concat out (rows path)))
            out)))
      (when limit-reached
        (array/push body "" (string "Result limit reached; narrow path or use skip=" (+ skip (length page)) " for the next page.")))
      (each note notes (array/push body "" note))
      (string/join body "\n"))))

# ---------------------------------------------------------------------------
# ast_edit (ast-edit.ts; rewrite templates as ast-grep-core's Fixer)

(defn- indent-at
  "get_indent_at_offset: the spaces that start offset's line, when only spaces precede it."
  [text offset]
  (var indent 0)
  (var i (- offset 1))
  (while (>= i 0)
    (def c (text i))
    (cond (= c 10) (break) (= c 32) (++ indent) (set indent 0))
    (-- i))
  indent)

(defn- reindent
  "indent_lines: text whose later lines sat at original spaces, moved to indent."
  [text original indent]
  (cond
    (not (string/find "\n" text)) text
    (= original indent) text
    (> original indent)
    (let [drop (- original indent)]
      (string/join (map |(let [n (min drop (length (take-while |(= $ 32) $)))] (string/slice $ n))
                        (string/split "\n" text))
                   "\n"))
    (let [[head & tail] (string/split "\n" text)
          pad (string/repeat " " (- indent original))]
      (string/join [head ;(map |(if (empty? $) $ (string pad $)) tail)] "\n"))))

(def- template-var
  (peg/compile ~(* (<- (between 1 3 "$")) (<- (some (+ (range "AZ" "09") "_"))))))

(defn- render-template
  "The replacement of match m in source text: out with its metavariables substituted
  (a capture's later lines re-indented to the template's), its later lines indented as the
  matched node's line."
  [out m text]
  (def singles (tabseq [[name span] :in (m :vars)] name span))
  (def multis (tabseq [[name nodes] :in (m :multi)] name nodes))
  (def b @"")
  (var at 0)
  (while (< at (length out))
    (def dollar (string/find "$" out at))
    (if (nil? dollar)
      (do (buffer/push b (string/slice out at)) (set at (length out)))
      (let [[sigils name] (or (peg/match template-var out dollar) [nil nil])]
        (buffer/push b (string/slice out at dollar))
        (if (nil? name)
          (do (buffer/push b "$") (set at (+ dollar 1)))
          (let [span (if (= 3 (length sigils))
                       (when-let [nodes (multis name)] (unless (empty? nodes) [((first nodes) 0) ((last nodes) 1)]))
                       (singles name))]
            (when span
              (def [s e] span)
              (buffer/push b (reindent (string/slice text s e) (indent-at text s) (indent-at out dollar))))
            (set at (+ dollar (length sigils) (length name))))))))
  (reindent (string b) 0 (indent-at text (m :s))))

(defn- first-line [s n]
  (def line (first (string/split "\n" s)))
  (var count 0)
  (var cut (length line))
  (for i 0 (length line)
    (unless (= 0x80 (band (line i) 0xC0))
      (when (= count n) (set cut i) (break))
      (++ count)))
  (string/slice line 0 cut))

(def- ast-edit-op?
  (fn [ops] (and (indexed? ops) (not (empty? ops))
                 (all |(and (dictionary? $) (string? ($ :pat)) (string? ($ :out))
                            (all |(or (= $ :pat) (= $ :out)) (keys $)))
                      ops))))

(defn omp-ast-edit [args io]
  (def ops (args :ops))
  (eachp [i op] ops (when (empty? (op :pat)) (errorf "`ops[%d].pat` must be a non-empty pattern" i)))
  (def seen @{})
  (each op ops
    (when (seen (op :pat)) (errorf "Duplicate rewrite pattern: %s" (op :pat)))
    (put seen (op :pat) true))
  (when (empty? (args :paths)) (error "`paths` must name at least one path"))
  # Rules apply in pattern order (normalize_rewrite_map).
  (def rules (sort-by |($ :pat) (array ;ops)))
  (def tagged (= :hashline (dyn :omp-edit-mode :replace)))
  (def result (run-targets io (string/join (args :paths) ";") nil (map |($ :pat) rules) max-ast-files))
  (when (zero? (result :searched))
    (error (string/join (filter identity ["ast_edit found no supported source files for the given path/glob"
                                          (grammar-note (result :missing))])
                        "\n")))
  # Stage every file before writing any.
  (def staged @[])
  (each f (result :files)
    (def file ((io :lines) (f :path) 1 nil))
    (when (not= (file :tag) (f :tag))
      (errorf "%s: the file changed during ast_edit; run it again" (f :path)))
    (def text (file :text))
    (def edits @[])
    (def kept @{})
    (eachp [k rule] rules
      (each m (f :matches)
        (when (= k (m :p))
          (def after (render-template (rule :out) m text))
          (def key [(m :s) (m :e) after])
          (unless (kept key)
            (when (some |(and (< ($ :s) (m :e)) (< (m :s) ($ :e))) edits)
              (errorf "%s: overlapping replacements detected; refine pattern to avoid ambiguous edits" (f :path)))
            (put kept key true)
            (array/push edits {:s (m :s) :e (m :e) :after after :before (m :text) :sl (m :sl) :sc (m :sc)})))))
    (def b @"")
    (var at 0)
    (each e (sort-by |($ :s) (array ;edits))
      (buffer/push b (string/slice text at (e :s)) (e :after))
      (set at (e :e)))
    (buffer/push b (string/slice text at))
    (array/push staged {:path (f :path) :edits edits :text (string b)}))
  (def total (sum (map |(length ($ :edits)) staged)))
  (def notes (filter identity [(parse-issues (result :warnings)) (grammar-note (result :missing))]))
  (if (zero? total)
    (string/join ["No replacements made" ;notes] "\n")
    (do
      (each s staged ((io :write) (s :path) (s :text)))
      (def tags (tabseq [s :in staged] (s :path) (let [t (native/hashline-tag (s :text))] (when tagged (remember io (s :path) t)) t)))
      (defn rows [path]
        (def out @[])
        (each e ((find |(= path ($ :path)) staged) :edits)
          (def ref (if tagged (string (e :sl) ":") (string (e :sl) ":" (e :sc) " ")))
          (array/push out (string "-" ref (first-line (e :before) 120)) (string "+" ref (first-line (e :after) 120))))
        out)
      (def paths (map |($ :path) staged))
      (def body
        (if (grouped? io (result :targets))
          (grouped-output paths (fn [path]
                                  [(string (if tagged (string "#" (tags path)) "")
                                           " (" (plural (length ((find |(= path ($ :path)) staged) :edits)) "replacement") ")")
                                   (rows path)]))
          (let [out @[]]
            (each path paths
              (unless (empty? out) (array/push out ""))
              (when tagged (array/push out (string "[" path "#" (tags path) "]")))
              (array/concat out (rows path)))
            out)))
      (when (result :limit) (array/push body "" "Limit reached; narrow paths."))
      (each note notes (array/push body "" note))
      (array/push body "" (string "Applied " (plural total "replacement") " in " (plural (length staged) "file") "."))
      (string/join body "\n"))))

# ---------------------------------------------------------------------------
# Declarations (OMP's prompts/tools/ast-grep.md and ast-edit.md, adapted: edits apply at
# once here, there is no `resolve` step)

(put omp-tool-specs "ast_grep"
     {:run omp-ast-grep
      :available (fn [] (not (empty? (native/ast-languages))))
      :params [[:pat :string true "AST pattern"]
               [:path :string false "File, directory or glob to search; several as a `;`-separated list (\"src; tests\"). Default: the working directory"]
               [:lang :string false "Language override, e.g. cpp for ambiguous .h files"]
               [:skip :integer false "Matches to skip"]]
      :description
      `Structural code search via ast-grep. Use when syntax shape matters more than text (calls, declarations, language constructs).
- Narrow each call to one language. ` "`pat`" ` is ONE AST pattern; separate calls for unrelated patterns.
- Set ` "`lang`" ` when extension inference is ambiguous (for example, ` "`cpp`" ` for ` "`.h`" `).
- ` "`$NAME`" ` captures one node; ` "`$_`" ` matches without binding; ` "`$$$NAME`" ` zero-or-more; ` "`$$$`" ` zero-or-more unbound. Use ` "`$$$NAME`" `, NOT ` "`$$NAME`" `. Names UPPERCASE, whole node — ` "`prefix$VAR`" ` fails.
- Same metavariable twice → MUST match identical code (` "`$A == $A`" ` matches ` "`x == x`" `, not ` "`x == y`" `).
- Patterns MUST parse as single AST node. Non-standalone → wrap: ` "`class $_ { … }`" `.
- TS: tolerate annotations — ` "`async function $NAME($$$ARGS): $_ { $$$BODY }`" `.
- Declaration forms are distinct — ` "`function foo`" `, method ` "`foo()`" `, ` "`const foo = () => {}`" `; search the right form before concluding absence.
- Loosest existence check: ` "`pat: \"executeBash\"`" ` with narrow ` "`path`" `.
AVOID repo-root scans — narrow ` "`path`" ` first. Parse issues = query failure, not absence: fix pattern or tighten ` "`path`" ` before concluding "no matches". Rows: *LINE|text per match (` "`meta:`" ` lists captures), 50 per page; ` "`skip`" ` pages.`})

(put omp-tool-specs "ast_edit"
     {:run omp-ast-edit
      :available (fn [] (not (empty? (native/ast-languages))))
      :params [[:ops ast-edit-op? true "Rewrite ops"
                {:type "array" :minItems 1 :description "Rewrite ops"
                 :items {:type "object" :additionalProperties false :required ["pat" "out"]
                         :properties {:pat {:type "string" :description "AST pattern"}
                                      :out {:type "string" :description "Replacement template"}}}}]
               [:paths |(and (indexed? $) (all string? $)) true "Files, directories or globs to rewrite"
                {:type "array" :minItems 1 :items {:type "string"} :description "Files, directories or globs to rewrite"}]]
      :description
      `Structural AST-aware rewrites via ast-grep. Use for codemods where text replace is unsafe. Mixed-language paths are fine: each file is parsed in its own language, and a pattern only rewrites files it parses in.
- Metavariables in ` "`pat`" ` (` "`$A`" `, ` "`$$$ARGS`" `) substitute into ` "`out`" `.
- Patterns match AST structure, not text. ` "`$NAME`" ` = one node; ` "`$_`" ` = unbound; ` "`$$$NAME`" ` = zero-or-more. Use ` "`$$$NAME`" `, NOT ` "`$$NAME`" `. Names UPPERCASE, whole node.
- Same metavariable twice → MUST match identical code.
- Rewrite patterns MUST parse as single AST node. Non-standalone → wrap: ` "`class $_ { … }`" `.
- Delete with empty ` "`out`" `: ` "`{\"pat\":\"console.log($$$)\",\"out\":\"\"}`" `.
- 1:1 substitution — no splitting/merging captures.
- The rewrite is applied at once; the result lists each change (-old/+new rows).
- Parse issues → malformed rewrite, not clean no-op. For one-off text edits, prefer the edit tool.`})

(array/push omp-tool-names "ast_grep" "ast_edit")
