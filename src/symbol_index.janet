# The kernel's per-project symbol index: where a name is defined and which
# lines use it, so `fs-symbol` answers definitions, references and a handle
# to each definition's source in one call instead of a grep, a read and
# another grep. `fs-read :outline true` reads a file's definitions with the
# lines each spans by the same patterns.
#
# Ported from pa-core's `symbol_index` (mod.rs, outline.rs). Definitions come
# from per-language line patterns (Rust, Python, JavaScript/TypeScript, Go,
# C/C++, and Janet), with no parser: a definition is the line that
# introduces a name. References come from each file's identifier set: a
# query reads only the files whose set holds the name and keeps the lines
# where it appears as a whole word. The index lives with the kernel; every
# query re-reads the files whose size or mtime changed, so an edited file
# never answers from its old lines. The walk skips `.git`, `node_modules`,
# `target` and the names the project's root `.gitignore` lists.

(use ./dsl)
(import ./types :as types)

(def max-files "Files indexed per project (the walk stops past it)." 20000)
(def max-file-bytes "A file larger than this is not indexed." (* 1024 1024))
(def max-line-chars "Characters of a shown line." 240)
(def source-lines "Lines of a definition's source kept under its handle." 80)

# ------------------------------------------------------------------
# Languages and their definition patterns

(def- languages
  {"rs" :rust "py" :python "pyi" :python
   "js" :script "jsx" :script "mjs" :script "cjs" :script "ts" :script "tsx" :script "mts" :script "cts" :script
   "go" :go "c" :c "h" :c "cc" :c "cpp" :c "cxx" :c "hpp" :c "hh" :c "janet" :janet})

(defn language-of
  "The language a path's definitions are read as (by its extension), or nil."
  [path]
  (def name (last (string/split "/" path)))
  (def dot (last (string/find-all "." name)))
  (when dot (languages (string/slice name (inc dot)))))

(def- grammar
  ~{:ident (* (+ (range "az" "AZ") "_") (any (+ (range "az" "AZ" "09") "_")))
    :sident (* (+ (range "az" "AZ") (set "_$")) (any (+ (range "az" "AZ" "09") (set "_$"))))
    :jident (some (if-not (+ :s (set "()[]{}\"'`;,@~|")) 1))
    :sp (some :s)
    :rust-mod (+ "async" "const" "unsafe" (* "extern" (? (* :sp "\"" (any (if-not "\"" 1)) "\""))))
    :rust-kind (+ "fn" "struct" "enum" "trait" "type" "mod" "union" "const" "static")
    :rust (+ (* (any :s) (? (* "pub" (? (* "(" (any (if-not ")" 1)) ")")) :sp))
                # A modifier is taken only when another modifier or a kind follows,
                # so `const CAP` reads `const` as the kind.
                (any (* :rust-mod :sp (> 0 (+ :rust-mod :rust-kind))))
                (<- :rust-kind) :sp (<- :ident))
             (* (any :s) (<- "macro_rules") "!" (any :s) (<- :ident)))
    :python (+ (* (any :s) (? (* "async" :sp)) (<- (+ "def" "class")) :sp (<- :ident))
               (* (<- "") (<- :ident) (any :s) (? (* ":" (some (if-not "=" 1)))) "=" (not "=")))
    :script (* (any :s) (? (* "export" :sp)) (? (* "default" :sp)) (? (* "declare" :sp))
               (? (* "abstract" :sp)) (? (* "async" :sp))
               (<- (+ (* "function" (? "*")) "class" "interface" "type" "enum" "const" "let" "var" "namespace"))
               :sp (<- :sident))
    :go (+ (* (<- "func") :sp (? (* "(" (any (if-not ")" 1)) ")" (any :s))) (<- :ident))
           (* (any :s) (<- (+ "type" "var" "const")) :sp (<- :ident)))
    :c (+ (* (any :s) (? (* "typedef" :sp)) (<- (+ "struct" "class" "enum" "union" "namespace")) :sp
             (<- :ident) (any :s) (+ (set ":{") -1))
          (* (any :s) "#" (any :s) (<- "define") :sp (<- :ident)))
    :janet (* (any :s) "("
              (<- (+ "def-tool" "def-skill" "def-agent" "def-source" "defmacro-" "defmacro" "defn-" "defn"
                     "defglobal" "def-" "def" "var-" "var"))
              :sp (<- :jident))})

(def- patterns
  (tabseq [lang :in [:rust :python :script :go :c :janet]]
    lang (peg/compile (merge grammar {:main lang}))))

(def- c-control-words ["return" "if" "while" "for" "switch" "else"])
(def- c-ident-peg (peg/compile ~(any (+ (<- (* (+ (range "az" "AZ") "_") (any (+ (range "az" "AZ" "09") "_")))) 1))))

(defn- c-function
  ```A C function's name on `line` when it reads as one's definition: not
  indented, no control word, the head before `(` only types and names, and
  no `;` after it.```
  [line]
  (def open (string/find "(" line))
  (when (and open (pos? (length line)) (not (index-of (line 0) [32 9 35]))
             (not (find |(index-of $ c-control-words) (peg/match c-ident-peg line)))
             (not (string/find ";" line open)))
    (def head (string/trimr (string/slice line 0 open)))
    (when (peg/match ~(* (any (+ (range "az" "AZ" "09") (set "_ \t*&:<>,"))) -1) head)
      # The name is the head's last identifier, ending it.
      (def name (last (peg/match c-ident-peg head)))
      (when (and name (string/has-suffix? name head)) name))))

(defn- ident-char? [lang c]
  (if (= lang :janet)
    (not (index-of c [32 9 10 13 40 41 91 93 123 125 34 39 96 59 44 64 126 124]))
    (or (<= 97 c 122) (<= 65 c 90) (<= 48 c 57) (= c 95) (= c 36))))

(defn- identifiers [lang line]
  (def out @[])
  (var start nil)
  (for i 0 (inc (length line))
    (def c (get line i))
    (if (and c (ident-char? lang c))
      (unless start (set start i))
      (when start
        (when (> (- i start) 1) (array/push out (string/slice line start i)))
        (set start nil))))
  out)

(defn parse
  ```The definitions ({:name :kind :line}) and the identifier set of a file's
  `text` read as `lang`.```
  [lang text]
  (def defs @[])
  (def ids @{})
  (eachp [i line] (string/split "\n" text)
    (def m (peg/match (patterns lang) line))
    (cond
      m (array/push defs {:name (m 1) :line (inc i)
                          :kind (if (= (m 0) "") (if (= lang :python) "variable" "function") (m 0))})
      (= lang :c) (when-let [name (c-function line)] (array/push defs {:name name :kind "function" :line (inc i)})))
    (each id (identifiers lang line) (put ids id true)))
  {:definitions defs :identifiers ids})

# ------------------------------------------------------------------
# Outline

(defn- indent [line]
  (var n 0)
  (var i 0)
  (while (and (< i (length line)) (index-of (line i) [32 9]))
    (+= n (if (= (line i) 9) 4 1))
    (++ i))
  n)

(defn- closes? [line]
  (def t (string/trim line))
  (or (= t "end") (and (not= t "") (all |(index-of $ [125 41 93 59 44]) t))))

(defn outline
  ```The outline of `text` read as `path`'s language: each definition
  {:name :kind :start :end} with the 1-based lines it spans (to the line
  before the next non-blank line indented no deeper, plus that line when it
  only closes a block; a Janet form to its closing paren), or nil for a
  language the index does not read.```
  [path text]
  (when-let [lang (language-of path)]
    (def lines (string/split "\n" (if (string/has-suffix? "\n" text) (string/slice text 0 -2) text)))
    (def n (length lines))
    (seq [d :in ((parse lang text) :definitions)]
      (def start (d :line))
      (def depth (indent (lines (dec start))))
      (var end n)
      (var at start)
      (var found false)
      (while (and (not found) (< at n))
        (def line (lines at))
        (unless (or (= (string/trim line) "") (> (indent line) depth))
          (set end (if (closes? line) (inc at) at))
          (set found true))
        (++ at))
      (while (and (> end start) (= (string/trim (lines (dec end))) "")) (-- end))
      {:name (d :name) :kind (d :kind) :start start :end end})))

# ------------------------------------------------------------------
# The index

(defn- ignored-names [root]
  (def text (try (slurp (string root "/.gitignore")) ([_] "")))
  (seq [line :in (string/split "\n" text)
        :let [t (string/trim (string/trimr line "/"))]
        :unless (or (= t "") (string/has-prefix? "#" t) (string/has-prefix? "!" t))]
    (string/trim t "/")))

(defn- glob-name? [glob name]
  (defn m [gi si]
    (cond
      (= gi (length glob)) (= si (length name))
      (= (glob gi) 42) (some |(m (inc gi) $) (range si (inc (length name))))
      (= si (length name)) false
      (or (= (glob gi) 63) (= (glob gi) (name si))) (m (inc gi) (inc si))
      false))
  (truthy? (m 0 0)))

(defn- project-files
  "The indexable files under `root`, relative and sorted: [[rel stat] ...]."
  [root]
  (def ignored (ignored-names root))
  (defn skip? [rel name]
    (or (index-of name [".git" "node_modules" "target"])
        (some |(if (string/find "/" $) (= $ rel) (glob-name? $ name)) ignored)))
  (def out @[])
  (def stack @[""])
  (while (and (not (empty? stack)) (< (length out) max-files))
    (def dir (array/pop stack))
    (each name (sort (or (try (os/dir (if (= dir "") root (string root "/" dir))) ([_] nil)) []))
      (def rel (if (= dir "") name (string dir "/" name)))
      (unless (skip? rel name)
        (when-let [st (os/lstat (string root "/" rel))]
          (case (st :mode)
            :directory (array/push stack rel)
            :file (when (and (language-of rel) (<= (st :size) max-file-bytes) (< (length out) max-files))
                    (array/push out [rel st]))
            nil)))))
  (sort-by first out))

(defn- refresh
  "Bring the index of `root` up to date: re-read changed files, drop gone ones."
  [index root]
  (def files (index :files))
  (def present @{})
  (each [rel st] (project-files root)
    (put present rel true)
    (def entry (files rel))
    (unless (and entry (= (entry :size) (st :size)) (= (entry :mtime) (st :modified)))
      (def text (try (slurp (string root "/" rel)) ([_] nil)))
      (if (and text (not (string/find "\0" text)))
        (put files rel (merge (parse (language-of rel) text) {:size (st :size) :mtime (st :modified)}))
        (put files rel nil))))
  (each rel (keys files) (unless (present rel) (put files rel nil))))

(defn- shown [line]
  (def t (string/trim line))
  (if (> (length t) max-line-chars) (string (string/slice t 0 max-line-chars) "…") t))

(defn- word-at? [lang line name]
  (some (fn [at]
          (def before (get line (dec at)))
          (def after (get line (+ at (length name))))
          (and (or (nil? before) (not (ident-char? lang before)))
               (or (nil? after) (not (ident-char? lang after)))))
        (string/find-all name line)))

(defn query
  ```Where `name` is defined and used under `root`, from `index` (a table the
  caller keeps between queries). Returns {:definitions [{:path :line :kind
  :text}] :sources [text ...] :references [{:path :line :text}]
  :truncated bool}: at most `max-references` references.```
  [index root name max-references]
  (refresh index root)
  (def defs @[])
  (def sources @[])
  (def refs @[])
  (var truncated false)
  (each rel (sort (keys (index :files)))
    (def entry (get-in index [:files rel]))
    (def defined (filter |(= ($ :name) name) (entry :definitions)))
    (when (or (not (empty? defined)) (get-in entry [:identifiers name]))
      (def lang (language-of rel))
      (def lines (string/split "\n" (slurp (string root "/" rel))))
      (each d defined
        (array/push defs {:path rel :line (d :line) :kind (d :kind) :text (shown (lines (dec (d :line))))})
        (def from (dec (d :line)))
        (def body (slice lines from (min (length lines) (+ from source-lines))))
        (array/push sources (string/join (if (= (last body) "") (slice body 0 -2) body) "\n")))
      (eachp [i line] lines
        (unless (or truncated (find |(= ($ :line) (inc i)) defined) (not (word-at? lang line name)))
          (if (= (length refs) max-references)
            (set truncated true)
            (array/push refs {:path rel :line (inc i) :text (shown line)}))))))
  {:definitions defs :sources sources :references refs :truncated truncated})

(def-tool fs-symbol
  ```Where one identifier is defined and used in this project, from an index
  the kernel keeps (Rust, Python, JavaScript/TypeScript, Go, C/C++ and Janet
  definitions read by line patterns): {:name :definitions :references
  :truncated :text}. Each location is {:path :line :text}; a definition also
  has :kind and, in a session that keeps paged-out output, :handle (its
  source, for output-read). At most :max-references references (default 50);
  :truncated says more exist.```
  {:effect :read}
  [name :string &named max-references [:integer 50]]
  (def K (ctx :kernel))
  (def root ((ctx :scope) :cwd))
  (unless (K :symbol-indexes) (put K :symbol-indexes @{}))
  (unless (get-in K [:symbol-indexes root]) (put (K :symbol-indexes) root @{:files @{}}))
  (def a (query (get-in K [:symbol-indexes root]) root name max-references))
  (def keep (ctx :host-call))
  (def defs (seq [[d src] :in (map tuple (a :definitions) (a :sources))]
              (if (and keep (ctx :output-store))
                (struct ;(kvs d) :handle (keep "output.keep" {:text src}))
                d)))
  (def text
    (string name ": " (length defs) " definition" (if (= 1 (length defs)) "" "s") ", "
            (length (a :references)) " reference" (if (= 1 (length (a :references))) "" "s")
            (if (a :truncated) " (truncated)" "")
            (string/join (map |(string "\n" ($ :path) ":" ($ :line) " [" ($ :kind) "] " ($ :text)
                                       (if ($ :handle) (string " " ($ :handle)) "")) defs))
            (string/join (map |(string "\n" ($ :path) ":" ($ :line) " " ($ :text)) (a :references)))))
  {:name name :definitions defs :references (a :references) :truncated (a :truncated) :text text})
