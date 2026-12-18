# Language servers: OMP's lsp tool (oh-my-pi, MIT: packages/coding-agent/src/lsp,
# prompts/tools/lsp.md). One owner for the server registry, the client and the tool.
#
# Registry: OMP's server table (agent/lsp-defaults.json, OMP's defaults.json verbatim) under
# the user's and the project's lsp.json/.lsp.json/lsp.yml/... files, merged lowest first as
# OMP's loadConfig does: ~/lsp.*, the user dirs (~/.omp/agent, ~/.pi/agent, ~/.claude), the
# project dirs (.omp, .pi, .claude), the project root. A file holds {"servers": {...}} or the
# servers directly; a server is {command, args, fileTypes, rootMarkers, languageId?,
# initOptions?, settings?, isLinter?, disabled?}, and a partial entry overrides the fields
# it names. A server serves the working directory when one of its root markers is there,
# else the nearest directory above a file that has one; its command resolves through the
# project's local bin directories, then PATH.
#
# Client: servers run with the user's authority (like MCP stdio servers), so cells reach
# them only with :shell access, through the hosted operation "lsp" (lsp-handlers). Each
# (server, root) gets one client, started on first use and shared by every session of the
# host until lsp-close: a native helper process (process.odin) speaking JSON-RPC in
# Content-Length frames (native/process-frame). Exchanges on one client take turns; while
# one waits for its answer it also answers the server's requests (workspace/configuration
# from the server's settings, workDoneProgress/create, registrations, workspace/applyEdit
# recorded for the cell to apply) and records diagnostics and progress. Documents are
# synchronised from disk before each use (didOpen, full-text didChange, didClose for files
# gone). A request has the call's deadline and the turn's cancel; either sends
# $/cancelRequest. The DAP client (agent/dap.janet) reuses the frame sender and reader
# (framed-send, framed-pump) and the turn-taking (taking-turns).
#
# Tool: (tool/lsp ...) in a cell (agent/cell-api.janet) and the model's `lsp` tool (lsp-tool)
# are one function, omp-lsp: the host answers with text, or with workspace edits that the
# cell applies itself through the native write path, so every file it changes passes the
# session's policy.

(def- lsp-root (or (get-in (curenv) ['omp/root :value]) "."))
(def lsp-defaults-file (string lsp-root "/agent/lsp-defaults.json"))
# Read as the module loads in the host (workers have no omp/root), so a precompiled agent
# carries the table (agent_image.odin).
(def- lsp-defaults-text
  (when (get-in (curenv) ['omp/root :value]) (try (slurp lsp-defaults-file) ([_] nil))))

(def lsp-default-timeout 20)
(def lsp-min-timeout 5)
(def lsp-max-timeout 300)
(def- single-diagnostics-wait 3)
(def- reference-context-limit 50)
(def- workspace-symbol-limit 200)
(def- max-diagnostic-targets 20)
(def- cancel-poll-seconds 0.05)
(def- shutdown-seconds 2)

(def lsp-actions ["diagnostics" "definition" "references" "hover" "symbols" "rename" "rename_file"
                  "code_actions" "type_definition" "implementation" "status" "reload" "capabilities" "request"])

# ---------------------------------------------------------------------------
# Paths and URIs

(defn- join-path [& parts] (string/join parts "/"))

(defn lsp-normalize-path
  "An absolute path without . and .. segments; relative paths are taken from cwd."
  [cwd path]
  (def full (if (string/has-prefix? "/" path) path (string cwd "/" path)))
  (def out @[])
  (each part (string/split "/" full)
    (case part
      "" nil
      "." nil
      ".." (array/pop out)
      (array/push out part)))
  (string "/" (string/join out "/")))

(defn- real [path] (or (try (os/realpath path) ([_] nil)) path))

(defn lsp-display-path
  "path relative to cwd when inside it, else absolute (OMP's formatPathRelativeToCwd)."
  [cwd path]
  (cond
    (= path cwd) "."
    (string/has-prefix? (string cwd "/") path) (string/slice path (+ 1 (length cwd)))
    path))

(def- uri-plain (string/from-bytes ;(range 48 58) ;(range 65 91) ;(range 97 123) ;(map chr ["-" "_" "." "~" "/"])))

(defn lsp-uri "file:// URI of an absolute path." [path]
  (def out @"file://")
  (each b path
    (if (string/check-set uri-plain (string/from-bytes b))
      (buffer/push-byte out b)
      (buffer/push-string out (string/format "%%%02X" b))))
  (string out))

(defn lsp-uri-path "The path of a file:// URI (other URIs are returned as they are)." [uri]
  (if (string/has-prefix? "file://" uri)
    (let [raw (string/slice uri 7)
          out @""]
      (var i 0)
      (while (< i (length raw))
        (def b (raw i))
        (if (and (= b (chr "%")) (<= (+ i 3) (length raw)))
          (do (buffer/push-byte out (scan-number (string/slice raw (+ i 1) (+ i 3)) 16)) (+= i 3))
          (do (buffer/push-byte out b) (++ i))))
      (string out))
    uri))

(defn- extension [path]
  (def name (last (string/split "/" path)))
  (def dot (last (string/find-all "." name)))
  (if (and dot (pos? dot)) (string/ascii-lower (string/slice name dot)) ""))

(defn- base-name [path] (last (string/split "/" path)))
(defn- parent-dir [path] (def i (last (string/find-all "/" path))) (if (and i (pos? i)) (string/slice path 0 i) "/"))

# LSP language ids that differ from the extension (OMP's utils/lang-from-path.ts).
(def- language-ids
  {"ts" "typescript" "cts" "typescript" "mts" "typescript" "tsx" "typescriptreact" "js" "javascript"
   "jsx" "javascriptreact" "mjs" "javascript" "cjs" "javascript" "rs" "rust" "h" "c" "cc" "cpp" "cxx" "cpp"
   "hh" "cpp" "hpp" "cpp" "hxx" "cpp" "inl" "cpp" "ipp" "cpp" "tpp" "cpp" "cppm" "cpp" "ixx" "cpp" "cu" "cpp"
   "cuh" "cpp" "ino" "cpp" "py" "python" "pyi" "python" "rb" "ruby" "gemspec" "ruby" "sh" "shellscript"
   "bash" "shellscript" "zsh" "shellscript" "pl" "perl" "pm" "perl" "kt" "kotlin" "kts" "kotlin" "sc" "scala"
   "sbt" "scala" "clj" "clojure" "cljs" "clojure" "edn" "clojure" "el" "emacs-lisp" "cs" "csharp" "fs" "fsharp"
   "htm" "html" "yml" "yaml" "md" "markdown" "mdx" "markdown" "tex" "latex" "gql" "graphql" "proto" "protobuf"
   "tf" "terraform" "tfvars" "hcl" "ex" "elixir" "exs" "elixir" "erl" "erlang" "hrl" "erlang" "hs" "haskell"
   "ml" "ocaml" "mli" "ocaml" "jl" "julia" "ps1" "powershell" "tla" "tlaplus" "m" "objective-c" "mm" "objective-cpp"})

(defn lsp-language-id [server path]
  (def name (string/ascii-lower (base-name path)))
  (def ext (string/slice (extension path) 1))
  (or (server :languageId)
      (cond
        (or (= name "dockerfile") (string/has-prefix? "dockerfile." name) (= name "containerfile")) "dockerfile"
        (or (= name "makefile") (= name "gnumakefile")) "makefile"
        (= name "cmakelists.txt") "cmake"
        (language-ids ext))
      (if (empty? ext) "plaintext" ext)))

# ---------------------------------------------------------------------------
# Positions: LSP columns count UTF-16 units unless the server chose utf-8 or utf-32.

(defn- continuation? [b] (= 0x80 (band b 0xC0)))

(defn lsp-column
  "The column of byte offset `at` in line, in the encoding's units."
  [line at encoding]
  (def end (min at (length line)))
  (case encoding
    "utf-8" end
    (do
      (var n 0)
      (for i 0 end
        (def b (line i))
        (unless (continuation? b) (+= n (if (and (>= b 0xF0) (not= encoding "utf-32")) 2 1))))
      n)))

(defn lsp-byte-offset
  "The byte offset in line of a column in the encoding's units (clamped to the line)."
  [line column encoding]
  (if (= encoding "utf-8")
    (min column (length line))
    (do
      (var units 0)
      (var i 0)
      (while (and (< i (length line)) (< units column))
        (+= units (if (and (>= (line i) 0xF0) (not= encoding "utf-32")) 2 1))
        (++ i)
        (while (and (< i (length line)) (continuation? (line i))) (++ i)))
      i)))

(defn- line-starts [text]
  (def starts @[0])
  (var at (string/find "\n" text))
  (while at
    (array/push starts (+ at 1))
    (set at (string/find "\n" text (+ at 1))))
  starts)

(defn- line-text [text starts n]
  (def s (starts n))
  (def e (if (< (+ n 1) (length starts)) (- (starts (+ n 1)) 1) (length text)))
  (def line (string/slice text s e))
  (if (string/has-suffix? "\r" line) (string/slice line 0 -2) line))

(defn- offset-of [text starts position encoding]
  (def n (position :line))
  (if (>= n (length starts))
    (length text)
    (+ (starts n) (lsp-byte-offset (line-text text starts n) (position :character) encoding))))

(defn- position-of [text starts at encoding]
  (var n (- (length starts) 1))
  (while (> (starts n) at) (-- n))
  {:line n :character (lsp-column (line-text text starts n) (- at (starts n)) encoding)})

# ---------------------------------------------------------------------------
# Symbols (OMP's parseSymbolSpec, resolveSymbolColumn, findSymbolInFile)

(defn lsp-parse-symbol
  "`name` or `name#N` (the Nth occurrence) as [name n]."
  [spec]
  (def m (peg/match '(* (<- (some (if-not (* "#" :d+ -1) 1))) "#" (<- :d+) -1) spec))
  (if m [(m 0) (max 1 (scan-number (m 1)))] [spec 1]))

(def- bare-identifier (peg/compile '(* (+ (range "az" "AZ") (set "$_")) (any (+ (range "az" "AZ" "09") (set "$_"))) -1)))
(defn- identifier-byte? [b] (or (<= 48 b 57) (<= 65 b 90) (<= 97 b 122) (= b 95) (= b 36)))

(defn- symbol-indexes [line symbol insensitive]
  (def hay (if insensitive (string/ascii-lower line) line))
  (def needle (if insensitive (string/ascii-lower symbol) symbol))
  (def bounded (peg/match bare-identifier symbol))
  (def out @[])
  (unless (empty? needle)
    (var from 0)
    (while (def at (string/find needle hay from))
      (def after (+ at (length needle)))
      (if (and bounded (or (and (pos? at) (identifier-byte? (hay (- at 1))))
                           (and (< after (length hay)) (identifier-byte? (hay after)))))
        (set from (+ at 1))
        (do (array/push out at) (set from after)))))
  out)

(defn lsp-symbol-column
  "Byte column of symbol spec on line n (1-based) of text; the first non-blank without one."
  [text n spec]
  (def lines (string/split "\n" text))
  (def line (get lines (- (max 1 n) 1) ""))
  (if (nil? spec)
    (or (first (peg/match '(* (any (set " \t\r")) ($)) line)) 0)
    (let [[symbol occurrence] (lsp-parse-symbol spec)
          exact (symbol-indexes line symbol false)
          found (if (empty? exact) (symbol-indexes line symbol true) exact)]
      (when (empty? found) (errorf "Symbol \"%s\" not found on line %d" symbol n))
      (when (> occurrence (length found))
        (errorf "Symbol \"%s\" occurrence %d is out of bounds on line %d (found %d)" symbol occurrence n (length found)))
      (found (- occurrence 1)))))

(defn lsp-find-symbol
  "[line (1-based) byte-column] of the spec's occurrence in text, case-insensitive as a fallback."
  [text spec path]
  (def [symbol occurrence] (lsp-parse-symbol spec))
  (def lines (string/split "\n" text))
  (var result nil)
  (each insensitive [false true]
    (unless result
      (var seen 0)
      (eachp [i line] lines
        (each column (symbol-indexes line symbol insensitive)
          (++ seen)
          (when (and (nil? result) (= seen occurrence)) (set result [(+ i 1) column]))))
      (when (and (nil? result) (pos? seen))
        (errorf "Symbol \"%s\" occurrence %d is out of bounds in %s (found %d)" symbol occurrence path seen))))
  (or result (errorf "Symbol \"%s\" not found in %s" symbol path)))

# ---------------------------------------------------------------------------
# Text edits (OMP's edits.ts sortAndValidateTextEdits / applyTextEdits)

(defn- compare-position [a b]
  (if (= (a :line) (b :line)) (- (a :character) (b :character)) (- (a :line) (b :line))))

(defn- format-range [r]
  (string (+ 1 (get-in r [:start :line])) ":" (+ 1 (get-in r [:start :character])) "-"
          (+ 1 (get-in r [:end :line])) ":" (+ 1 (get-in r [:end :character]))))

(defn lsp-apply-edits
  "text with LSP TextEdits applied (positions in encoding); overlapping edits are refused."
  [text edits encoding]
  (each e edits (when (= 2 (e :insertTextFormat)) (error "snippet-formatted LSP edits are unsupported")))
  (def ordered (sort (seq [i :range [0 (length edits)]] [i (edits i)])
                     (fn [[ia a] [ib b]]
                       (def c (compare-position (get-in a [:range :start]) (get-in b [:range :start])))
                       (if (zero? c) (> ia ib) (> c 0)))))
  (def unique @[])
  (each [_ e] ordered
    (def prev (last unique))
    (unless (and prev (deep= (prev :range) (e :range)) (= (prev :newText) (e :newText))
                 (not (deep= (get-in e [:range :start]) (get-in e [:range :end]))))
      (array/push unique e)))
  (for i 0 (- (length unique) 1)
    (def later ((unique i) :range))
    (def earlier ((unique (+ i 1)) :range))
    (when (> (compare-position (earlier :end) (later :start)) 0)
      (errorf "overlapping LSP edits: %s conflicts with %s; LSP produced inconsistent edits"
              (format-range earlier) (format-range later))))
  (def starts (line-starts text))
  (var out text)
  (each e unique
    (def from (offset-of text starts (get-in e [:range :start]) encoding))
    (def to (max from (offset-of text starts (get-in e [:range :end]) encoding)))
    (set out (string (string/slice out 0 from) (or (e :newText) "") (string/slice out to))))
  out)

# ---------------------------------------------------------------------------
# Output formats (OMP's utils.ts)

(def- severity-names {1 "error" 2 "warning" 3 "info" 4 "hint"})
(defn lsp-severity [n] (get severity-names (or n 1) "unknown"))

(defn- strip-noise [message]
  (string/trim
    (string/join (filter |(let [t (string/trim $)]
                            (not (or (string/has-prefix? "for further information visit" t)
                                     (string/has-prefix? "http://" t) (string/has-prefix? "https://" t))))
                         (string/split "\n" message))
                 "\n")))

(defn lsp-format-diagnostic
  "`path:L:C [severity] [source] message (code)`."
  [d path]
  (def start (get-in d [:range :start]))
  (string path ":" (+ 1 (start :line)) ":" (+ 1 (start :character)) " [" (lsp-severity (d :severity)) "] "
          (if (d :source) (string "[" (d :source) "] ") "") (strip-noise (string (d :message)))
          (if (and (d :code) (not= "" (d :code))) (string " (" (d :code) ")") "")))

(defn lsp-diagnostics-summary [diagnostics]
  (def counts @{"error" 0 "warning" 0 "info" 0 "hint" 0})
  (each d diagnostics (def s (lsp-severity (d :severity))) (when (counts s) (++ (counts s))))
  (def parts (seq [[name label] :in [["error" "error(s)"] ["warning" "warning(s)"] ["info" "info(s)"] ["hint" "hint(s)"]]
                   :when (pos? (counts name))]
               (string (counts name) " " label)))
  (if (empty? parts) "no issues" (string/join parts ", ")))

(defn lsp-unique-diagnostics
  "Repeats of one range and message dropped, sorted by severity, position and message."
  [diagnostics]
  (def seen @{})
  (def unique @[])
  (each d diagnostics
    (def key (string/format "%j" [(d :range) (d :message)]))
    (unless (seen key) (put seen key true) (array/push unique d)))
  (sort unique (fn [a b]
                 (def key |[(or ($ :severity) 1) (get-in $ [:range :start :line]) (get-in $ [:range :start :character])
                            (string ($ :message))])
                 (< (key a) (key b)))))

(defn lsp-grouped-diagnostics
  "OMP's formatGroupedDiagnosticMessages: rows under folded `# dir/` / `## file` headers."
  [messages]
  (def by-file @{})
  (def order @[])
  (def ungrouped @[])
  (each m messages
    (if-let [[path rest] (peg/match '(* (<- (some (if-not (* ":" :d+ ":" :d+ :s) 1))) ":" (<- (* :d+ ":" :d+ :s (any 1)))) m)]
      (do (unless (by-file path) (put by-file path @[]) (array/push order path))
        (array/push (by-file path) (string "  " rest)))
      (array/push ungrouped m)))
  (if (empty? order)
    (string/join ungrouped "\n")
    (let [out @[]]
      (each [kind depth name key] (omp-tree-events order)
        (when (and (not (empty? out)) (or (zero? depth) (= kind :dir))) (array/push out ""))
        (def hashes (string/repeat "#" (+ depth 1)))
        (if (= kind :dir)
          (array/push out (string hashes " " name "/"))
          (array/concat out [(string hashes " " name)] (by-file key))))
      (unless (empty? ungrouped) (array/concat out [""] ungrouped))
      (string/join out "\n"))))

(defn lsp-format-location [cwd location]
  (def start (get-in location [:range :start]))
  (string (lsp-display-path cwd (lsp-uri-path (location :uri))) ":" (+ 1 (start :line)) ":" (+ 1 (start :character))))

(defn- location-context [location cwd]
  (def header (string "  " (lsp-format-location cwd location)))
  (def path (lsp-uri-path (location :uri)))
  (def text (when (= :file (os/stat path :mode)) (try (slurp path) ([_] nil))))
  (if (nil? text)
    header
    (let [lines (string/split "\n" (string/replace-all "\r\n" "\n" text))
          target (+ 1 (get-in location [:range :start :line]))
          from (max 1 (- target 1))
          to (min (length lines) (+ target 1))]
      (string/join [header ;(seq [n :range-to [from to]] (string "    " n ": " (lines (- n 1))))] "\n"))))

(defn lsp-locations
  "Location, Location[], LocationLink or LocationLink[] as Locations."
  [result]
  (cond
    (nil? result) @[]
    (dictionary? result) (lsp-locations [result])
    (seq [l :in result :when (or (l :uri) (l :targetUri))]
      (if (l :uri) l {:uri (l :targetUri) :range (or (l :targetSelectionRange) (l :targetRange))}))))

# Symbol kinds drawn with the unicode preset's glyphs (OMP's symbolKindToIcon).
(def- kind-icons {1 "📄" 2 "📁" 3 "📁" 4 "📦" 5 "⬢" 6 "⟲" 9 "⟲" 11 "⬢" 12 "⟲" 23 "📁"})
(defn- kind-icon [kind] (get kind-icons kind "•"))

(defn- format-document-symbol [s &opt indent]
  (def indent (or indent 0))
  [(string (string/repeat "  " indent) (kind-icon (s :kind)) " " (s :name) (if (s :detail) (string " " (s :detail)) "")
           " @ line " (+ 1 (get-in s [:selectionRange :start :line])))
   ;(mapcat |(format-document-symbol $ (+ indent 1)) (or (s :children) []))])

(defn- matching-document-symbols [symbols needle]
  (def out @[])
  (defn visit [s containers]
    (if (string/find needle (string/ascii-lower (s :name)))
      (let [[head & rest] (format-document-symbol s)]
        (array/push out (if (empty? containers) head (string head " (in " (string/join containers ".") ")")))
        (array/concat out rest))
      (each child (or (s :children) []) (visit child [;containers (s :name)]))))
  (each s symbols (visit s []))
  out)

(defn- format-symbol-information [s cwd]
  (string (kind-icon (s :kind)) " " (s :name) (if (s :containerName) (string " (" (s :containerName) ")") "")
          " @ " (lsp-format-location cwd (s :location))))

(defn lsp-hover-text [contents]
  (cond
    (bytes? contents) (string contents)
    (indexed? contents) (string/join (map lsp-hover-text contents) "\n\n")
    (and (dictionary? contents) (bytes? (contents :value))) (string (contents :value))
    (string/format "%j" contents)))

(defn- format-code-action [action index]
  (string index ": [" (or (action :kind) "action") "] " (action :title)
          (if (action :isPreferred) " (preferred)" "")
          (if (action :disabled) (string " (disabled: " (get-in action [:disabled :reason]) ")") "")))

(defn lsp-pretty-json
  "JSON.stringify(value, null, 2) (keys sorted)."
  [value &opt indent]
  (def indent (or indent ""))
  (def inner (string indent "  "))
  (cond
    (and (indexed? value) (empty? value)) "[]"
    (indexed? value)
    (string "[\n" (string/join (map |(string inner (lsp-pretty-json $ inner)) value) ",\n") "\n" indent "]")
    (and (dictionary? value) (empty? value)) "{}"
    (dictionary? value)
    (string "{\n" (string/join (seq [k :in (sort (map string (keys value)))]
                                 (def v (let [x (get value (keyword k))] (if (nil? x) (get value k) x)))
                                 (string inner (json-encode k) ": " (lsp-pretty-json v inner)))
                               ",\n")
            "\n" indent "}")
    (json-encode value)))

(defn- status-mark [kind] ({:success "✔" :warning "⚠" :error "✘"} kind))

# ---------------------------------------------------------------------------
# Registry

(defn- plain
  "Nested data with string keys (YAML gives strings, JSON keywords)."
  [x]
  (cond
    (dictionary? x) (tabseq [[k v] :pairs x] (string k) (plain v))
    (indexed? x) (map plain x)
    x))

(defn- raw-servers [value]
  (def value (if (dictionary? value) value {}))
  (def servers (if (dictionary? (get value :servers (get value "servers")))
                 (get value :servers (get value "servers"))
                 (tabseq [[k v] :pairs value :unless (= "idleTimeoutMs" (string k))] k v)))
  (tabseq [[name server] :pairs servers :when (dictionary? server)]
    (string name) (tabseq [[k v] :pairs server] (keyword k) (plain v))))

(defn- strings [x] (when (indexed? x) (let [s (filter |(and (string? $) (not (empty? $))) x)] (unless (empty? s) s))))

# A server's settings as used, or nil when they lack a command, file types or root markers.
(defn- normalize-server [name raw]
  (def file-types (or (strings (raw :fileTypes))
                      (when (dictionary? (raw :extensionToLanguage)) (strings (keys (raw :extensionToLanguage))))))
  (def markers (or (strings (raw :rootMarkers)) (when (raw :extensionToLanguage) ["."])))
  (when (and (string? (raw :command)) (not (empty? (raw :command))) file-types markers)
    (merge raw {:name name :fileTypes file-types :rootMarkers markers
                :args (filter string? (or (raw :args) []))
                :initOptions (if (dictionary? (raw :initOptions)) (raw :initOptions) (raw :initializationOptions))})))

# OMP's configFileSources("lsp"), highest precedence first.
(defn lsp-config-files [cwd home agent-dir &opt base]
  (def base (or base "lsp"))
  (def names (seq [ext :in ["json" "yaml" "yml"] dot :in ["" "."]] (string dot base "." ext)))
  (def dirs [cwd (join-path cwd ".omp") (join-path cwd ".pi") (join-path cwd ".claude")
             agent-dir (join-path home ".pi" "agent") (join-path home ".claude") home])
  (seq [dir :in (distinct dirs) name :in names] (join-path dir name)))

# Servers OMP runs through its own non-LSP clients (biome, swiftlint CLI linters).
(def- cli-linters {"biome" true "swiftlint" true})

(defn- glob-match? [glob name]
  (def parts (string/split "*" glob))
  (if (= 1 (length parts))
    (= glob name)
    (let [head (first parts) tail (last parts) stop (- (length name) (length tail))]
      (var at (length head))
      (var ok (and (string/has-prefix? head name) (string/has-suffix? tail name) (<= at stop)))
      (each part (slice parts 1 -2)
        (if-let [i (and ok (string/find part name at))] (set at (+ i (length part))) (set ok false)))
      (and ok (<= at stop)))))

(defn- has-markers? [dir markers]
  (var entries nil)
  (some (fn [marker]
          (if (string/find "*" marker)
            (do (unless entries (set entries (try (os/dir dir) ([_] @[]))))
              (some |(glob-match? marker $) entries))
            (or (= marker ".") (os/stat (join-path dir marker)))))
        markers))

(defn- nearest-marker-dir [path markers]
  (var dir (parent-dir path))
  (var found nil)
  (while (and (nil? found) dir)
    (if (has-markers? dir markers) (set found dir) (set dir (if (= dir "/") nil (parent-dir dir)))))
  found)

# Project-local bin directories, checked before PATH (OMP's LOCAL_BIN_PATHS).
(def- python-markers ["pyproject.toml" "ty.toml" "requirements.txt" "setup.py" "setup.cfg" "Pipfile"
                      "pyrightconfig.json" "ruff.toml" ".ruff.toml"])
(def- local-bins
  [[["package.json" "package-lock.json" "yarn.lock" "pnpm-lock.yaml"] "node_modules/.bin"]
   [python-markers ".venv/bin"] [python-markers "venv/bin"] [python-markers ".env/bin"]
   [["Gemfile" "Gemfile.lock"] "vendor/bundle/bin"] [["Gemfile" "Gemfile.lock"] "bin"]
   [["go.mod" "go.sum" "go.work"] "bin"]])

(defn- executable? [path]
  (and (= :file (os/stat path :mode)) (truthy? (string/find "x" (or (os/stat path :permissions) "")))))

(defn lsp-resolve-command
  "The executable command names, from dir's local bins or PATH; nil when it does not resolve."
  [command dir &opt path-var]
  (if (string/find "/" command)
    (let [p (lsp-normalize-path dir command)] (when (executable? p) p))
    (or (some (fn [[markers bin]]
                (when (has-markers? dir markers)
                  (let [p (join-path dir bin command)] (when (executable? p) p))))
              local-bins)
        (some |(let [p (join-path $ command)] (when (executable? p) p))
              (filter |(not (empty? $)) (string/split ":" (or path-var (os/getenv "PATH") "")))))))

# Shared with the DAP adapter registry (agent/dap.janet).
(def lsp-plain plain)
(def lsp-has-markers? has-markers?)

(defn lsp-load-config
  "Servers for cwd: {:servers {name server} serving cwd (markers there, command resolved),
  :nested {name server} (markers elsewhere), :unresolved {name server}, :errors [..]}."
  [cwd &named home agent-dir defaults-file]
  (def home (or home (os/getenv "HOME") "/"))
  (def agent-dir (or agent-dir (try ((omp-dirs :cwd cwd) :agent-dir) ([_] (join-path home ".omp" "agent")))))
  (def merged @{})
  (def errors @[])
  (defn layer [servers]
    (eachp [name raw] servers
      (def candidate (if (merged name) (merge (merged name) raw) raw))
      (if (normalize-server name candidate) (put merged name candidate)
        (array/push errors (string "LSP server '" name "' is missing command, fileTypes or rootMarkers")))))
  (layer (raw-servers (json-decode (if defaults-file (slurp defaults-file)
                                      (or lsp-defaults-text (slurp lsp-defaults-file))))))
  (each path (reverse (lsp-config-files cwd home agent-dir))
    (when-let [file (omp-read-config-file path)]
      (if (file :error) (array/push errors (string path ": " (file :error))) (layer (raw-servers (file :value))))))
  (def config @{:cwd cwd :servers @{} :nested @{} :unresolved @{} :errors errors})
  (eachp [name raw] merged
    (def server (normalize-server name raw))
    (unless (or (nil? server) (server :disabled) (cli-linters name))
      (when (= name "omnisharp")
        (put server :args (map |(if (= $ "$PID") (string (os/getpid)) $) (server :args))))
      (cond
        (not (has-markers? cwd (server :rootMarkers))) (put (config :nested) name server)
        (if-let [command (lsp-resolve-command (server :command) cwd)]
          (put (config :servers) name (merge server {:resolved command :root cwd}))
          (put (config :unresolved) name server)))))
  # OMP prefers tsc's native LSP only when it speaks it; here the language server stays.
  (when (get-in config [:servers "typescript-language-server"]) (put (config :servers) "typescript-native" nil))
  config)

(defn- handles? [server path]
  (def ext (extension path))
  (def name (string/ascii-lower (base-name path)))
  (some (fn [t]
          (def t (string/ascii-lower t))
          (def bare (if (string/has-prefix? "." t) (string/slice t 1) t))
          (or (= t ext) (= t name) (and (not (empty? ext)) (= bare (string/slice ext 1))) (= bare name)))
        (server :fileTypes)))

(defn lsp-servers-for-file
  "[name server] pairs for path, primary servers before linters; a server whose markers are
  not in cwd serves from the nearest directory above the file that has them."
  [config path]
  (def found @[])
  (eachp [name server] (config :servers)
    (when (handles? server path) (array/push found [name server])))
  (eachp [name server] (config :nested)
    (when (handles? server path)
      (when-let [dir (nearest-marker-dir path (server :rootMarkers))
                 command (lsp-resolve-command (server :command) dir)]
        (array/push found [name (merge server {:resolved command :root dir})]))))
  (sort found (fn [[na a] [nb b]] (if (= (truthy? (a :isLinter)) (truthy? (b :isLinter))) (< na nb) (not (a :isLinter))))))

(defn- describe-missing [config path]
  (def ext (let [e (extension path)] (if (empty? e) (base-name path) e)))
  (def reasons @[])
  (eachp [name server] (config :unresolved)
    (when (handles? server path) (array/push reasons (string name ": `" (server :command) "` not found on PATH"))))
  (eachp [name server] (config :nested)
    (when (handles? server path)
      (if-let [dir (nearest-marker-dir path (server :rootMarkers))]
        (array/push reasons (string name ": `" (server :command) "` not found on PATH"))
        (array/push reasons (string name ": no " (string/join (server :rootMarkers) ", ")
                                    " in the file's directory or its parents")))))
  (if (empty? reasons)
    (string "No language server handles " ext " files")
    (string "No language server for " ext ":\n" (string/join (map |(string "  " $) (sort reasons)) "\n"))))

# ---------------------------------------------------------------------------
# Client

(def lsp-client-capabilities
  # UTF-16 positions (no positionEncodings offer), so columns read as OMP's do.
  {:textDocument
   {:synchronization {:didSave true :dynamicRegistration false :willSave false :willSaveWaitUntil false}
    :hover {:contentFormat ["markdown" "plaintext"] :dynamicRegistration false}
    :definition {:dynamicRegistration false :linkSupport true}
    :typeDefinition {:dynamicRegistration false :linkSupport true}
    :implementation {:dynamicRegistration false :linkSupport true}
    :references {:dynamicRegistration false}
    :documentSymbol {:dynamicRegistration false :hierarchicalDocumentSymbolSupport true
                     :symbolKind {:valueSet (range 1 27)}}
    :rename {:dynamicRegistration false :prepareSupport true}
    :codeAction {:dynamicRegistration false
                 :codeActionLiteralSupport {:codeActionKind {:valueSet ["quickfix" "refactor" "refactor.extract" "refactor.inline"
                                                                        "refactor.rewrite" "source" "source.organizeImports" "source.fixAll"]}}
                 :resolveSupport {:properties ["edit"]}}
    :publishDiagnostics {:relatedInformation true :versionSupport true :tagSupport {:valueSet [1 2]}
                         :codeDescriptionSupport true :dataSupport true}
    :diagnostic {:dynamicRegistration false}}
   :window {:workDoneProgress true}
   :workspace {:applyEdit true :workspaceEdit {:documentChanges true :resourceOperations ["create" "rename" "delete"]
                                               :failureHandling "abort"}
               :configuration true :workspaceFolders true
               :symbol {:dynamicRegistration false :symbolKind {:valueSet (range 1 27)}}}})

(defn new-lsp
  "The host's language-server clients, started on first use; options are for tests:
  :home and :agent-dir locate the user's lsp files, :defaults-file the server table."
  [&named home agent-dir defaults-file]
  @{:clients @{} :configs @{} :home home :agent-dir agent-dir :defaults-file defaults-file})

(defn lsp-config [lsp cwd]
  (or (get-in lsp [:configs cwd])
      (let [config (lsp-load-config cwd :home (lsp :home) :agent-dir (lsp :agent-dir) :defaults-file (lsp :defaults-file))]
        (put (lsp :configs) cwd config)
        config)))

(defn- remaining [until] (max 0 (- until (os/clock :monotonic))))
(defn- cancelled? [cancel] (and cancel (cancel :cancelled)))

(defn- retire [lsp client]
  (put client :dead true)
  (when (= client (get-in lsp [:clients (client :key)])) (put (lsp :clients) (client :key) nil))
  (native/process-close (client :process)))

# --- framed peers: one implementation for LSP and DAP (agent/dap.janet) -------------------

(defn framed-send
  "Sends body to a helper process in a Content-Length frame: true, or :timeout (not
  reading), :closed or :cancelled."
  [process body]
  (native/process-send process (string "Content-Length: " (length body) "\r\n\r\n" body)))

(defn framed-pump
  "Reads Content-Length framed JSON messages from process, handing each decoded object to
  hear, until hear returns a value (returned), (ready?) holds before a read (:ready), until
  (an os/clock :monotonic time) passes (:timeout) or the stream ends (:closed). A cancel
  ({:cancelled true}, polled every 50 ms) raises \"cancelled\"."
  [process until cancel hear &opt ready?]
  (var found nil)
  (while (nil? found)
    (when (and cancel (cancel :cancelled)) (error "cancelled"))
    (def left (max 0 (- until (os/clock :monotonic))))
    (cond
      (and ready? (ready?)) (set found :ready)
      (<= left 0) (set found :timeout)
      (let [body (native/process-frame process (if cancel (min cancel-poll-seconds left) left))]
        (case body
          :timeout nil
          :cancelled (error "cancelled")
          :closed (set found :closed)
          (let [message (try (json-decode body) ([_] nil))]
            (when (dictionary? message) (set found (hear message))))))))
  found)

(defn taking-turns
  "Runs f while holding peer's turn (its :turn, an (ev/chan 1)): exchanges on one helper
  process take turns."
  [peer f]
  (ev/give (peer :turn) true)
  (defer (ev/take (peer :turn)) (f)))

(defn- send-text [lsp client body]
  (case (framed-send (client :process) body)
    :cancelled (error "cancelled")
    :timeout (errorf "language server %s is not reading" (client :name))
    :closed (do (retire lsp client) (errorf "language server %s exited" (client :name)))))

(defn- send [lsp client message] (send-text lsp client (json-encode (merge {:jsonrpc "2.0"} message))))

# A response that may carry null, which a table cannot hold.
(defn- respond [lsp client id result]
  (send-text lsp client (string "{\"id\":" (json-encode id) ",\"jsonrpc\":\"2.0\",\"result\":" (json-encode result) "}")))

(defn- setting-at [settings section]
  (if (or (nil? section) (empty? section))
    settings
    (reduce (fn [at key] (when (dictionary? at) (get at key))) settings (string/split "." section))))

(defn- answer-server [lsp client message]
  (def id (message :id))
  (def params (or (message :params) {}))
  (case (message :method)
    "workspace/configuration"
    (respond lsp client id (seq [item :in (or (params :items) [])]
                             (setting-at (get-in client [:server :settings]) (item :section))))
    "workspace/workspaceFolders"
    (respond lsp client id [{:uri (lsp-uri (client :root)) :name (base-name (client :root))}])
    "workspace/applyEdit"
    (do (array/push (client :server-edits) (params :edit))
      (respond lsp client id {:applied true}))
    "window/workDoneProgress/create" (respond lsp client id nil)
    "client/registerCapability" (respond lsp client id nil)
    "client/unregisterCapability" (respond lsp client id nil)
    "window/showMessageRequest" (respond lsp client id nil)
    "window/showDocument" (respond lsp client id {:success false})
    (if (string/has-suffix? "/refresh" (message :method))
      (respond lsp client id nil)
      (send lsp client {:id id :error {:code -32601 :message (string (message :method) " is not supported by this client")}}))))

(defn- hear [client message]
  (def params (or (message :params) {}))
  (case (message :method)
    "textDocument/publishDiagnostics"
    (do
      (unless (nil? (params :version)) (put client :versioned true))
      (put (client :diagnostics) (params :uri)
           {:diagnostics (or (params :diagnostics) @[]) :version (params :version) :seq (++ (client :seq))}))
    "$/progress"
    (let [token (string/format "%j" (params :token))
          value (or (params :value) {})]
      (case (value :kind)
        "begin" (put (client :progress) token @{:title (value :title) :message (value :message) :percentage (value :percentage)})
        "report" (when-let [p ((client :progress) token)]
                   (when (value :message) (put p :message (value :message)))
                   (when (value :percentage) (put p :percentage (value :percentage))))
        "end" (put (client :progress) token nil)))
    nil))

# Reads messages (answering and recording as it goes) until (done? message) holds for one,
# which is returned, or until is reached (:timeout). A cancel stops the wait.
(defn- pump [lsp client done? until cancel]
  (def found
    (framed-pump (client :process) until cancel
                 (fn [message]
                   (cond
                     (and (message :method) (not (nil? (message :id)))) (answer-server lsp client message)
                     (message :method) (hear client message))
                   (when (done? message) message))))
  (when (= found :closed) (retire lsp client) (errorf "language server %s exited" (client :name)))
  found)

# One request: its result, or an error {:lsp-error code :message m}; on the deadline
# {:lsp-timeout method}. A cancel or deadline tells the server with $/cancelRequest.
(defn- request [lsp client method params until cancel]
  (def id (++ (client :next-id)))
  (send lsp client (if (nil? params) {:id id :method method} {:id id :method method :params params}))
  (defn abandon [] (try (send lsp client {:method "$/cancelRequest" :params {:id id}}) ([_] nil)))
  (def reply (try (pump lsp client |(and (= id ($ :id)) (nil? ($ :method))) until cancel)
               ([err] (when (= err "cancelled") (abandon)) (error err))))
  (when (= reply :timeout) (abandon) (error @{:lsp-timeout method}))
  (when-let [e (reply :error)]
    (error @{:lsp-error (e :code) :message (string (or (e :message) "error") (if (e :code) (string " (" (e :code) ")") ""))}))
  (reply :result))

(defn- notify [lsp client method params] (send lsp client {:method method :params params}))

(defn- start-client [lsp key name server until cancel]
  (def root (server :root))
  (def client @{:key key :name name :server server :root root :turn (ev/chan 1) :next-id 0 :seq 0
                :open @{} :diagnostics @{} :progress @{} :server-edits @[] :status "starting"})
  (put client :process (native/process-open [(server :resolved) ;(server :args)] nil root))
  (put (lsp :clients) key client)
  (try
    (taking-turns client
      (fn []
        (def info (request lsp client "initialize"
                           {:processId (os/getpid) :rootUri (lsp-uri root) :rootPath root
                            :capabilities lsp-client-capabilities :initializationOptions (server :initOptions)
                            :workspaceFolders [{:uri (lsp-uri root) :name (base-name root)}]}
                           until cancel))
        (put client :capabilities (or (get info :capabilities) @{}))
        (put client :encoding (or (get-in info [:capabilities :positionEncoding]) "utf-16"))
        (notify lsp client "initialized" {})
        (notify lsp client "workspace/didChangeConfiguration" {:settings (or (server :settings) {})})
        (put client :status "ready")))
    ([err]
      (retire lsp client)
      (put client :status "error")
      (def cause (cond (and (table? err) (err :lsp-timeout)) "initialize timed out"
                       (and (table? err) (err :message)) (err :message)
                       (string err)))
      (if (= cause "cancelled") (error "cancelled")
        (errorf "Failed to initialize LSP server %s: %s" (server :command) cause))))
  client)

(defn- client-for [lsp name server until cancel]
  (def key (string name "\0" (server :root)))
  (def open (get-in lsp [:clients key]))
  (if (and open (not (open :dead)) (deep= (map |(get-in open [:server $]) [:resolved :args :initOptions :settings])
                                          (map |(server $) [:resolved :args :initOptions :settings])))
    (do
      (when (= "starting" (open :status)) (taking-turns open (fn [])))
      (when (open :dead) (errorf "Failed to initialize LSP server %s" (server :command)))
      open)
    (do (when open (retire lsp open))
      (start-client lsp key name server until cancel))))

(defn- shutdown-client [lsp client]
  (unless (client :dead)
    (try
      (do (request lsp client "shutdown" nil (+ (os/clock :monotonic) shutdown-seconds) nil)
        (notify lsp client "exit" nil))
      ([_] nil))
    (retire lsp client)))

(defn lsp-close
  "Shuts every client down (shutdown, exit, then the process group is killed)."
  [lsp]
  (each client (values (lsp :clients)) (shutdown-client lsp client)))

# --- documents ---------------------------------------------------------------------------

(defn- read-text [path]
  (case (os/stat path :mode)
    nil (errorf "File not found: %s" path)
    :file (slurp path)
    :directory (errorf "%s is a directory" path)
    (errorf "Cannot open '%s': it is not a regular file" path)))

# Brings the server's copy of path up to date from disk: :opened, :changed or :same.
(defn- sync-file [lsp client path]
  (def text (string (read-text path)))
  (def uri (lsp-uri path))
  (if-let [document ((client :open) uri)]
    (if (= text (document :text))
      :same
      (do (put document :text text) (++ (document :version))
        (notify lsp client "textDocument/didChange"
                {:textDocument {:uri uri :version (document :version)} :contentChanges [{:text text}]})
        :changed))
    (do
      (put (client :open) uri @{:text text :version 1 :path path})
      (notify lsp client "textDocument/didOpen"
              {:textDocument {:uri uri :languageId (lsp-language-id (client :server) path) :version 1 :text text}})
      :opened)))

# Makes a push server publish an unchanged document's diagnostics again: one that echoes
# document versions gets it closed and reopened (it publishes on open, and the version
# names that report); one that does not gets its text again as a change.
(defn- republish [lsp client path]
  (def uri (lsp-uri path))
  (when-let [document ((client :open) uri)]
    (++ (document :version))
    (if (client :versioned)
      (do
        (notify lsp client "textDocument/didClose" {:textDocument {:uri uri}})
        (notify lsp client "textDocument/didOpen"
                {:textDocument {:uri uri :languageId (lsp-language-id (client :server) path) :version (document :version)
                                :text (document :text)}}))
      (notify lsp client "textDocument/didChange"
              {:textDocument {:uri uri :version (document :version)} :contentChanges [{:text (document :text)}]}))))

# Every open document from disk; one that is gone is closed.
(defn- sync-open-files [lsp client]
  (eachp [uri document] (table/clone (client :open))
    (if (= :file (os/stat (document :path) :mode))
      (sync-file lsp client (document :path))
      (do (put (client :open) uri nil)
        (notify lsp client "textDocument/didClose" {:textDocument {:uri uri}})))))

(defn- active-progress [client]
  (def p (first (values (client :progress))))
  (when p
    (string/join (filter identity [(p :title) (p :message) (when (p :percentage) (string (p :percentage) "%"))]) " ")))

# Diagnostics for path published (or pulled) after `since`, or nil when none came in time.
(defn- fresh-diagnostics [lsp client path since until cancel]
  (def uri (lsp-uri path))
  (def version (get-in client [:open uri :version]))
  (if (get-in client [:capabilities :diagnosticProvider])
    (let [report (request lsp client "textDocument/diagnostic" {:textDocument {:uri uri}} until cancel)
          pulled (if (= "unchanged" (get report :kind)) (get-in client [:pulled uri] @[]) (or (get report :items) @[]))]
      (put-in client [:pulled uri] pulled)
      [;pulled ;(get-in client [:diagnostics uri :diagnostics] [])])
    (let [fresh? (fn [] (when-let [d (get-in client [:diagnostics uri])]
                          (and (> (d :seq) since) (or (not (client :versioned)) (= (d :version) version)))))]
      (unless (fresh?) (pump lsp client (fn [_] (fresh?)) until cancel))
      (when (fresh?) (get-in client [:diagnostics uri :diagnostics])))))

# ---------------------------------------------------------------------------
# Actions

(def- action-providers
  {"definition" [:definitionProvider "textDocument/definition"]
   "type_definition" [:typeDefinitionProvider "textDocument/typeDefinition"]
   "implementation" [:implementationProvider "textDocument/implementation"]
   "references" [:referencesProvider "textDocument/references"]
   "hover" [:hoverProvider "textDocument/hover"]
   "code_actions" [:codeActionProvider "textDocument/codeAction"]
   "symbols" [:documentSymbolProvider "textDocument/documentSymbol"]
   "rename" [:renameProvider "textDocument/rename"]})

(def- cross-file {"definition" true "type_definition" true "implementation" true "references" true
                  "rename" true "code_actions" true})

(defn- serves? [client action]
  (def [capability] (or (action-providers action) []))
  (or (nil? capability) (let [v (get-in client [:capabilities capability])] (and (not (nil? v)) (not= v false)))))

(defn- method-not-found? [err]
  (and (table? err) (or (= -32601 (err :lsp-error))
                        (let [m (string/ascii-lower (string (err :message)))]
                          (some |(string/find $ m) ["method not found" "unhandled method" "not supported"])))))

# The workspace edit as a plan the cell applies: [{:kind "text" :path p :edits [..]} | {:kind "create" :path p}].
(defn- edit-plan [edit cwd]
  (def plan @[])
  (defn path-of [uri] (lsp-display-path cwd (lsp-uri-path uri)))
  (if-let [changes (edit :documentChanges)]
    (each change changes
      (case (change :kind)
        nil (array/push plan {:kind "text" :path (path-of (get-in change [:textDocument :uri])) :edits (change :edits)})
        "create" (array/push plan {:kind "create" :path (path-of (change :uri)) :overwrite (get-in change [:options :overwrite])
                                   :ignore (get-in change [:options :ignoreIfExists])})
        (errorf "the workspace edit %ss %s; file renames and deletions are not available here"
                (change :kind) (path-of (or (change :uri) (change :oldUri))))))
    (each [uri edits] (sort (pairs (or (edit :changes) {})))
      (unless (empty? edits) (array/push plan {:kind "text" :path (path-of (string uri)) :edits edits}))))
  plan)

(defn- format-edit-preview [edit cwd]
  (def rows @[])
  (defn path-of [uri] (lsp-display-path cwd (lsp-uri-path uri)))
  (each [uri edits] (sort (pairs (or (edit :changes) {})))
    (array/push rows (string (path-of (string uri)) ": " (length edits) " edit" (if (> (length edits) 1) "s" ""))))
  (each change (or (edit :documentChanges) [])
    (case (change :kind)
      nil (let [n (length (change :edits))]
            (array/push rows (string (path-of (get-in change [:textDocument :uri])) ": " n " edit" (if (> n 1) "s" ""))))
      "create" (array/push rows (string "CREATE: " (path-of (change :uri))))
      "rename" (array/push rows (string "RENAME: " (path-of (change :oldUri)) " ❯ " (path-of (change :newUri))))
      "delete" (array/push rows (string "DELETE: " (path-of (change :uri))))))
  rows)

(defn- status-text [lsp config]
  (def names (sort (keys (config :servers))))
  (if (empty? names)
    "No language servers configured for this project"
    (string "Language servers: "
            (string/join (seq [name :in names]
                           (def client (get-in lsp [:clients (string name "\0" (config :cwd))]))
                           (string name " ("
                                   (cond
                                     (or (nil? client) (client :dead)) "configured, not started"
                                     (and (= "ready" (client :status)) (active-progress client))
                                     (string "indexing: " (active-progress client))
                                     (client :status))
                                   ")"))
                         ", ")
            "\n  note: 'configured, not started' means the binary resolves on PATH but no request has spawned it yet; 'ready' means a client process is live for this cwd; 'indexing' means it is live but still importing or indexing the project, so its diagnostics may be missing.")))

(defn- diagnostics-of-file [lsp config cwd target detailed until cancel]
  (def path (lsp-normalize-path cwd target))
  (def rel (lsp-display-path cwd path))
  (def servers (lsp-servers-for-file config path))
  (if (empty? servers)
    [(string (status-mark :error) " " target ": " (describe-missing config path))]
    (let [all @[] failed @[] reported @[] unreported @[] indexing @{}]
      (each [name server] servers
        (try
          (let [client (client-for lsp name server until cancel)
                diagnostics
                (taking-turns client
                  (fn []
                    (def since (client :seq))
                    (def state (sync-file lsp client path))
                    (sync-open-files lsp client)
                    (when (= :same state)
                      (unless (get-in client [:capabilities :diagnosticProvider]) (republish lsp client path)))
                    (def wait (if (server :isLinter) (min until (+ (os/clock :monotonic) single-diagnostics-wait)) until))
                    (fresh-diagnostics lsp client path since wait cancel)))
                progress (active-progress client)]
            (cond
              (nil? diagnostics) (array/push unreported name)
              (and progress (empty? diagnostics)) (do (put indexing name progress) (array/push unreported name))
              (do (when progress (put indexing name progress))
                (array/concat all diagnostics) (array/push reported name))))
          ([err] (if (= err "cancelled") (error err) (array/push failed name)))))
      (def unique (lsp-unique-diagnostics all))
      (def lines @[])
      (cond
        (and (empty? reported) (empty? unreported))
        (array/push lines (string (status-mark :error) " " rel ": all language servers failed (" (string/join failed ", ") ")"))
        (not (empty? unique))
        (let [summary (lsp-diagnostics-summary unique)]
          (array/push lines (if detailed (string (status-mark :error) " " rel ": " summary) (string summary ":")))
          (array/push lines (lsp-grouped-diagnostics (map |(lsp-format-diagnostic $ rel) unique))))
        (and (not (empty? reported)) (not (empty? unreported)))
        (let [partial (string "no issues from " (string/join reported ", "))]
          (array/push lines (if detailed (string (status-mark :warning) " " rel ": " partial) partial)))
        (not (empty? reported))
        (array/push lines (if detailed (string (status-mark :success) " " rel ": no issues") "OK")))
      (def silent (filter |(nil? (indexing $)) unreported))
      (unless (empty? silent)
        (array/push lines (string (status-mark :warning) " " rel ": no diagnostics report yet from "
                                  (string/join silent ", ") "; retry once it finishes analyzing")))
      (eachp [name progress] indexing
        (array/push lines (string (status-mark :warning) " " rel ": " name " is still indexing (" progress "); "
                                  (if (index-of name unreported) "diagnostics not available yet" "diagnostics may be incomplete")
                                  ", retry once it finishes")))
      (when (and (not (empty? failed)) (or (not (empty? reported)) (not (empty? unreported))))
        (array/push lines (string (status-mark :warning) " " rel ": some servers failed (" (string/join failed ", ") ")")))
      lines)))

(defn- diagnostics-action [lsp config cwd args until cancel]
  (def file (args :file))
  (cond
    (nil? file) "Error: file parameter required. Use `*` for workspace-wide diagnostics or a path/glob for specific files."
    (= file "*") "Workspace diagnostics are not available here. Pass a file path or glob instead of \"*\"."
    (let [targets (or (args :targets) (filter |(not (empty? $)) (map string/trim (string/split ";" file))))
          detailed (or (> (length targets) 1) (args :truncated))
          out @[]]
      (when (empty? targets) (break (string "No files matched pattern: " file)))
      (when (args :truncated)
        (array/push out (string (status-mark :warning) " Pattern matched more than " max-diagnostic-targets
                                " files; showing first " max-diagnostic-targets ". Narrow the glob or use workspace diagnostics.")))
      (eachp [i target] targets
        (if (and detailed (zero? (remaining until)))
          (do (array/push out (string (status-mark :warning) " Deadline reached; unverified: "
                                      (string/join (slice targets i) ", ")))
            (break))
          (array/concat out (diagnostics-of-file lsp config cwd target detailed until cancel))))
      (string/join out "\n"))))

(defn- workspace-symbols [lsp config cwd query until cancel]
  (def query (string/trim (or query "")))
  (when (empty? query) (break "Error: query parameter required for workspace symbol search"))
  (def servers (sort (pairs (config :servers))))
  (when (empty? servers) (break "No language server found for this action"))
  (def found @[])
  (def responding @[])
  (def failures @[])
  (def non-providers @[])
  (each [name server] servers
    (try
      (let [client (client-for lsp name server until cancel)]
        (if (get-in client [:capabilities :workspaceSymbolProvider])
          (let [result (taking-turns client (fn [] (sync-open-files lsp client)
                                              (request lsp client "workspace/symbol" {:query query} until cancel)))
                needle (string/ascii-lower query)]
            (array/push responding name)
            (array/concat found (filter |(some (fn [f] (string/find needle (string/ascii-lower f)))
                                               [($ :name) (or ($ :containerName) "") (lsp-uri-path (get-in $ [:location :uri] ""))])
                                        (or result []))))
          (array/push non-providers name)))
      ([err] (if (= err "cancelled") (error err)
               (array/push failures (string "  " name ": " (if (table? err) (or (err :message) "timed out") err)))))))
  (def failure-section (if (empty? failures) "" (string "\nServer failures:\n" (string/join failures "\n"))))
  (when (empty? responding)
    (break (string "Workspace symbol search failed: "
                   (if (empty? failures)
                     (string "no configured language server implements workspace/symbol (" (string/join non-providers ", ") ")")
                     "all language servers failed")
                   failure-section)))
  (def seen @{})
  (def unique (filter |(let [k (string/format "%j" [($ :name) ($ :containerName) ($ :kind) ($ :location)])]
                         (unless (seen k) (put seen k true)))
                      found))
  (if (empty? unique)
    (string "No symbols matching \"" query "\"" failure-section)
    (string "Found " (length unique) " symbol(s) matching \"" query "\":\n"
            (string/join (map |(string "  " (format-symbol-information $ cwd)) (take workspace-symbol-limit unique)) "\n")
            (if (> (length unique) workspace-symbol-limit)
              (string "\n[…" (- (length unique) workspace-symbol-limit) " symbols elided…]") "")
            failure-section)))

(defn- capabilities-action [lsp config cwd args until cancel]
  (def servers (if (and (args :file) (not= "*" (args :file)))
                 (lsp-servers-for-file config (lsp-normalize-path cwd (args :file)))
                 (sort (pairs (config :servers)))))
  (cond
    (and (empty? servers) (args :file) (not= "*" (args :file))) "No language server found for this file"
    (empty? servers) "No language servers configured"
    (string/join
      (seq [[name server] :in servers]
        (try (let [client (client-for lsp name server until cancel)]
               (string name ":\n  capabilities: " (string/replace-all "\n" "\n  " (lsp-pretty-json (client :capabilities)))))
          ([err] (if (= err "cancelled") (error err)
                   (string name ": failed to start (" (if (table? err) (err :message) err) ")")))))
      "\n")))

(defn- reload-client [lsp name client until cancel]
  (if (= name "typescript-language-server")
    (do (shutdown-client lsp client) (string "Restarted " name))
    (taking-turns client
      (fn []
        (notify lsp client "workspace/didChangeConfiguration" {:settings (or (get-in client [:server :settings]) {})})
        (sync-open-files lsp client)
        (string "Reloaded " name)))))

(defn- reload-all [lsp cwd until cancel]
  (put (lsp :configs) cwd nil)
  (def config (lsp-config lsp cwd))
  (def stopped @[])
  (eachp [key client] (table/clone (lsp :clients))
    (when (= cwd (client :root))
      (def server (get-in config [:servers (client :name)]))
      (unless (and server (deep= (map |(get-in client [:server $]) [:resolved :args :initOptions :settings])
                                 (map |(server $) [:resolved :args :initOptions :settings])))
        (shutdown-client lsp client)
        (array/push stopped (client :name)))))
  (def servers (sort (pairs (config :servers))))
  (if (empty? servers)
    "No language server found for this action"
    (string/join
      [;(if (empty? stopped) [] [(string "Stopped " (length stopped) " server(s) with superseded configuration: "
                                         (string/join stopped ", "))])
       ;(seq [[name server] :in servers]
          (try (reload-client lsp name (client-for lsp name server until cancel) until cancel)
            ([err] (if (= err "cancelled") (error err)
                     (string "Failed to reload " name ": " (if (table? err) (err :message) err))))))]
      "\n")))

(defn- raw-request [lsp config cwd args until cancel]
  (def method (string/trim (or (args :query) "")))
  (when (empty? method)
    (break "Error: action=request requires `query` to specify the LSP method name (e.g., 'rust-analyzer/expandMacro')"))
  (def path (when (and (args :file) (not= "*" (args :file))) (lsp-normalize-path cwd (args :file))))
  (def servers (if path (lsp-servers-for-file config path) (sort (pairs (config :servers)))))
  (when (empty? servers) (break (if path "No language server found for this file" "No language servers configured")))
  (def [name server] (first servers))
  (def params
    (cond
      (args :payload) (try (json-decode (args :payload))
                        ([err] (break (string "Error: invalid JSON in payload: " err))))
      path (if (args :line)
             (let [text (string (read-text path))]
               {:textDocument {:uri (lsp-uri path)} :position {:line (- (args :line) 1) :character (lsp-symbol-column text (args :line) (args :symbol))}})
             {:textDocument {:uri (lsp-uri path)}})
      {}))
  (def client (client-for lsp name server until cancel))
  (try
    (let [result (taking-turns client (fn [] (when path (sync-file lsp client path))
                                        (request lsp client method params until cancel)))]
      (string name " ← " method ":\n" (cond (nil? result) "null" (bytes? result) result (lsp-pretty-json result))))
    ([err]
      (when (or (= err "cancelled") (and (table? err) (err :lsp-timeout))) (error err))
      (def preview (json-encode params))
      (string "LSP error from " name " on " method ": " (if (table? err) (err :message) err)
              "\n  params: " (if (> (length preview) 400) (string (string/slice preview 0 397) "...") preview)))))

# Picks the first server for the file that advertises the action (OMP's selectClientForAction).
(defn- select-client [lsp candidates action until cancel]
  (def notes @[])
  (var fallback nil)
  (var chosen nil)
  (each [name server] candidates
    (unless chosen
      (try
        (let [client (client-for lsp name server until cancel)]
          (if (serves? client action)
            (set chosen [name client])
            (do (unless fallback (set fallback [name client]))
              (array/push notes (string name ": does not implement " (get-in action-providers [action 1]))))))
        ([err]
          (when (or (= 1 (length candidates)) (= err "cancelled")) (error err))
          (array/push notes (string name ": failed to start (" (if (table? err) (err :message) err) ")"))))))
  [(or chosen fallback) notes])

# A file action: definition, type_definition, implementation, references, hover, symbols,
# rename, code_actions, reload. Returns text or {:before :apply plan :encoding :after}.
(defn- file-action [lsp config cwd args until cancel]
  (def action (args :action))
  (def path (lsp-normalize-path cwd (args :file)))
  (def candidates (lsp-servers-for-file config path))
  (when (empty? candidates) (break (describe-missing config path)))
  (def ext (let [e (extension path)] (if (empty? e) (base-name path) e)))
  (def [selected notes] (select-client lsp candidates action until cancel))
  (unless selected
    (break (string "No configured language server for " ext " supports " action ":\n"
                   (string/join (map |(string "  " $) notes) "\n"))))
  (def [name client] selected)
  (when (= action "reload") (break (reload-client lsp name client until cancel)))
  (def text (string (read-text path)))
  (def symbol (args :symbol))
  (when (and (args :line) (nil? symbol) (index-of action ["references" "rename" "definition"])
             (not (get-in client [:server :isLinter])))
    (error @{:tool-error (string "symbol is required for project-aware " action
                                 "; pass symbol=<name>, optionally symbol#N for repeated occurrences")}))
  (def located (when (and symbol (nil? (args :line)) (not= action "symbols")) (lsp-find-symbol text symbol path)))
  (def line (if located (located 0) (or (args :line) 1)))
  (def column (if located (located 1) (lsp-symbol-column text line symbol)))
  (def lines (string/split "\n" text))
  (def line-text (let [l (get lines (- line 1) "")] (if (string/has-suffix? "\r" l) (string/slice l 0 -2) l)))
  (def encoding (client :encoding))
  (def uri (lsp-uri path))
  (def position {:line (- line 1) :character (lsp-column line-text column encoding)})
  (def where {:textDocument {:uri uri} :position position})
  (defn ask [method params] (request lsp client method params until cancel))
  (defn locations-output [method none noun]
    (def found (lsp-locations (ask method where)))
    (if (empty? found) none
      (string "Found " (length found) " " noun "(s):\n" (string/join (map |(location-context $ cwd) found) "\n"))))
  (def result
    (try
      (taking-turns client
        (fn []
          (def since (client :seq))
          (def state (sync-file lsp client path))
          (when (cross-file action) (sync-open-files lsp client))
          (case action
            "definition" (locations-output "textDocument/definition" "No definition found" "definition")
            "type_definition" (locations-output "textDocument/typeDefinition" "No type definition found" "type definition")
            "implementation" (locations-output "textDocument/implementation" "No implementation found" "implementation")
            "references"
            (let [found (or (ask "textDocument/references" (merge where {:context {:includeDeclaration true}})) [])]
              (if (empty? found)
                "No references found"
                (string "Found " (length found) " reference(s):\n"
                        (string/join [;(map |(location-context $ cwd) (take reference-context-limit found))
                                      ;(if (> (length found) reference-context-limit)
                                         [(string "  ... " (- (length found) reference-context-limit)
                                                  " additional reference(s) shown without context")
                                          ;(map |(string "  " (lsp-format-location cwd $)) (drop reference-context-limit found))]
                                         [])]
                                     "\n"))))
            "hover" (let [r (ask "textDocument/hover" where)]
                      (if (and r (not (nil? (r :contents)))) (lsp-hover-text (r :contents)) "No hover information"))
            "symbols"
            (let [found (ask "textDocument/documentSymbol" {:textDocument {:uri uri}})
                  rel (lsp-display-path cwd path)
                  query (when (args :query) (string/trim (args :query)))
                  needle (when query (string/ascii-lower query))]
              (if (or (nil? found) (empty? found))
                "No symbols found"
                (let [rows (if (get (first found) :selectionRange)
                             (if needle (matching-document-symbols found needle) (mapcat format-document-symbol found))
                             (seq [s :in found
                                   :when (or (nil? needle) (string/find needle (string/ascii-lower (s :name)))
                                             (string/find needle (string/ascii-lower (or (s :containerName) ""))))]
                               (string (kind-icon (s :kind)) " " (s :name) " @ line " (+ 1 (get-in s [:location :range :start :line])))))]
                  (if (empty? rows)
                    (string "No symbols matching \"" query "\" in " rel)
                    (string "Symbols" (if needle (string " matching \"" query "\"") "") " in " rel ":\n" (string/join rows "\n"))))))
            "rename"
            (let [new-name (or (args :new_name) (break "Error: new_name parameter required for rename"))
                  edit (ask "textDocument/rename" (merge where {:newName new-name}))]
              (cond
                (nil? edit) "Rename returned no edits"
                (= false (args :apply))
                (string "Rename preview:\n" (string/join (map |(string "  " $) (format-edit-preview edit cwd)) "\n"))
                @{:before "Applied rename:" :apply (edit-plan edit cwd) :encoding encoding}))
            "code_actions"
            (let [_ (when (not= state :same)
                      (try (fresh-diagnostics lsp client path since
                                              (min until (+ (os/clock :monotonic) single-diagnostics-wait)) cancel)
                        ([err] (when (= err "cancelled") (error err)))))
                  diagnostics (get-in client [:diagnostics uri :diagnostics] [])
                  query (string/trim (or (args :query) ""))
                  actions-for (fn [only] (or (ask "textDocument/codeAction"
                                                  {:textDocument {:uri uri} :range {:start position :end position}
                                                   :context (merge {:diagnostics diagnostics :triggerKind 1} (if only {:only only} {}))})
                                             @[]))
                  found (if (and (not (args :apply)) (not (empty? query)))
                          (actions-for [query])
                          (let [base (actions-for nil)
                                seen (tabseq [a :in base] (json-encode a) true)]
                            [;base ;(filter |(not (seen (json-encode $))) (actions-for ["source"]))]))]
              (cond
                (empty? found) "No code actions available"
                (not (args :apply)) (string (length found) " code action(s):\n" (string/join (seq [i :range [0 (length found)]] (string "  " (format-code-action (found i) i))) "\n"))
                (let [index (when (peg/match '(* :d+ -1) query) (scan-number query))
                      preferred (filter |($ :isPreferred) found)
                      chosen (cond
                               (empty? query) (cond (= 1 (length found)) (first found) (= 1 (length preferred)) (first preferred))
                               index (get found index)
                               (find |(string/find (string/ascii-lower query) (string/ascii-lower ($ :title))) found))]
                  (if (nil? chosen)
                    (string (if (empty? query)
                              "apply=true needs query (an action's title or index) to choose among"
                              (string "No code action matches \"" query "\". Available actions:"))
                            "\n" (string/join (seq [i :range [0 (length found)]] (string "  " (format-code-action (found i) i))) "\n"))
                    (let [command? (string? (chosen :command))
                          resolved (if (or command? (chosen :edit) (not (get-in client [:capabilities :codeActionProvider :resolveProvider])))
                                     chosen
                                     (try (ask "codeAction/resolve" chosen) ([err] (if (= err "cancelled") (error err) chosen))))
                          commands @[]]
                      (array/clear (client :server-edits))
                      (cond
                        command? (do (ask "workspace/executeCommand" {:command (chosen :command) :arguments (or (chosen :arguments) [])})
                                   (array/push commands (chosen :command)))
                        (resolved :command)
                        (do (ask "workspace/executeCommand" {:command (get-in resolved [:command :command])
                                                             :arguments (or (get-in resolved [:command :arguments]) [])})
                          (array/push commands (get-in resolved [:command :command]))))
                      (def edits [;(if (and (not command?) (resolved :edit)) [(resolved :edit)] []) ;(client :server-edits)])
                      (if (and (empty? edits) (empty? commands))
                        (string "Action \"" (chosen :title) "\" has no workspace edit or command to apply")
                        @{:before (string "Applied \"" (resolved :title) "\":")
                          :apply (mapcat |(edit-plan $ cwd) edits) :encoding encoding
                          :commands commands}))))))
            (string "Unknown action: " action))))
      ([err]
        (if (and (method-not-found? err) (action-providers action))
          (break (string "No configured language server for " ext " supports " action ":\n"
                         (string/join (map |(string "  " $) (distinct [;notes (string name ": does not implement " (get-in action-providers [action 1]))])) "\n")))
          (error err)))))
  (def prefix (if located (string symbol " at line " line ":\n") ""))
  (def suffix (if (and (cross-file action) (active-progress client))
                (string "\nnote: " name " is still indexing; results may be incomplete") ""))
  (if (table? result)
    (merge result {:before (string prefix (result :before)) :after suffix})
    (string prefix result suffix)))

(defn lsp-operation
  "Runs one validated lsp tool call for a session rooted at cwd within seconds:
  {:text t} or {:before :apply :encoding :after :commands} for the cell to apply."
  [lsp cwd args seconds &opt cancel]
  (def cwd (real cwd))
  (def action (args :action))
  (def budget (min (or (args :timeout) lsp-default-timeout) (max 1 (- seconds 1))))
  (def until (+ (os/clock :monotonic) budget))
  (def config (lsp-config lsp cwd))
  (def outcome
    (try
      (case action
        "status" (status-text lsp config)
        "diagnostics" (diagnostics-action lsp config cwd args until cancel)
        "capabilities" (capabilities-action lsp config cwd args until cancel)
        "request" (raw-request lsp config cwd args until cancel)
        "rename_file" "rename_file is not available here: moving files needs the write path to rename; use bash `mv`, then lsp rename for the symbols."
        (cond
          (and (= action "symbols") (or (nil? (args :file)) (= "*" (args :file))))
          (workspace-symbols lsp config cwd (args :query) until cancel)
          (and (= action "reload") (or (nil? (args :file)) (= "*" (args :file))))
          (reload-all lsp cwd until cancel)
          (nil? (args :file)) "Error: file parameter required. Use `*` for workspace scope where supported."
          (= "*" (args :file)) "Error: file parameter required. Use `*` for workspace scope where supported."
          (try (file-action lsp config cwd args until cancel)
            # As OMP's: a file action's failure is its answer, but for the tool's own errors.
            ([err] (if (and (bytes? err) (not= err "cancelled")) (error @{:lsp-error true :message err}) (error err))))))
      ([err]
        (cond
          (= err "cancelled") (error err)
          (and (table? err) (err :tool-error)) (error (err :tool-error))
          (and (table? err) (err :lsp-timeout))
          (errorf "LSP %s timed out after %ds. The server may still be indexing; try again or pass timeout=<larger>." action budget)
          (and (table? err) (err :lsp-error)) (string "LSP error: " (err :message))
          (error err)))))
  (if (string? outcome) {:text outcome} outcome))

(defn lsp-handlers
  "The hosted operation for eval cells (sessions with :shell access only): payloads and
  results travel as JSON; cwd is the session's root, cancel the turn's."
  [lsp cwd &opt cancel]
  {"lsp" (fn [[payload] seconds] (json-encode (lsp-operation lsp cwd (json-decode payload) seconds cancel)))})

# ---------------------------------------------------------------------------
# The tool (the cell function and the model tool)

(def lsp-params
  [[:action :string true (string "One of: " (string/join lsp-actions ", "))]
   [:file :string false "File path; `*` for workspace scope (symbols, reload); diagnostics also take globs and `;` lists"]
   [:line :integer false "1-based line number"]
   [:symbol :string false "Symbol on the line (substring); `name#N` picks the Nth occurrence"]
   [:query :string false "Symbol query, code action title/index or kind, or the raw request's method"]
   [:new_name :string false "New name (rename)"]
   [:apply :boolean false "Apply edits (rename: default true; code_actions: default false)"]
   [:timeout :number false "Timeout in seconds; raises or lowers the default (range 5–300)."]
   [:payload :string false "Raw request params as JSON (request)"]])

(def lsp-description
  "Symbol-aware code intelligence from language servers — navigation, refactors, and diagnostics where text tools miss callsites.

<operations>
- Position-based: `file` + `line` + `symbol` (substring; `#N` for Nth match). `line` is 1-indexed.
- `rename` — applies by default; `apply: false` previews. Project-aware lookups ERROR without `symbol` — no silent fallback on missing/ambiguous matches.
- `code_actions` — lists by default; apply ONE with `apply: true` + `query` (title substring or index).
- `diagnostics` — path, glob (`src/**/*.ts`), or `;`-separated paths.
- `symbols` — `file` lists file symbols; `file: \"*\"` + `query` searches workspace.
- `reload` — restart one server (`file`) or all (`*`); `reload *` re-reads LSP config.
- `request` — raw: `query` = method, `payload` = JSON params (else auto-built).
- `status`, `capabilities` — the configured servers and what they offer.
</operations>

<timeout>
Default: whole call 20s; project-aware diagnostics wait 20s. `timeout` sets both for this call — raise it for a server still indexing or cold-starting, lower it to fail fast. Capped at 300s.
</timeout>

<critical>
- Symbol-aware work (rename, references, definition, code actions) MUST use `lsp` whenever a server is available.
  It follows shadowing, re-exports, and cross-file usages text tools miss.
- NEVER do a cross-file rename with sed/hand edits when `lsp` `rename` can — text renames silently drop callsites.
- Reach for `code_actions` on imports, quick-fixes, and server-known refactors before editing by hand.
</critical>")

# Applies a plan from the host with the cell's io (native reads and writes): every file's
# edits are computed before any file is written.
(defn- apply-plan [plan encoding io]
  (def writes @[])
  (def applied @[])
  (each op plan
    (case (op :kind)
      "create"
      (let [exists (try ((io :lines) (op :path) 1 1) ([_] nil))]
        (cond
          (and exists (op :ignore) (not (op :overwrite))) nil
          (and exists (not (op :overwrite))) (errorf "cannot create %s: it exists" (op :path))
          (do (array/push writes [(op :path) ""]) (array/push applied (string "Created " (op :path))))))
      "text"
      (let [prior (find |(= (op :path) ($ 0)) (reverse writes))
            text (if prior (prior 1)
                   (let [file (try ((io :lines) (op :path) 1 nil)
                                ([err] (errorf "cannot read %s: %s" (op :path) err)))]
                     (when (file :dir) (errorf "%s is a directory" (op :path)))
                     (file :text)))]
        (array/push writes [(op :path) (lsp-apply-edits text (op :edits) encoding)])
        (array/push applied (string "Applied " (length (op :edits)) " edit(s) to " (op :path))))))
  (def final @{})
  (def order @[])
  (each [path text] writes (unless (final path) (array/push order path)) (put final path text))
  (each path order ((io :write) path (final path)))
  applied)

(defn omp-lsp
  "OMP's lsp tool: args checked against lsp-params; io as the coding tools' plus
  :lsp (fn [payload]) -> the host's reply."
  [args io]
  (def action (args :action))
  (unless (index-of action lsp-actions)
    (errorf "action must be one of: %s" (string/join lsp-actions ", ")))
  (when-let [t (args :timeout)]
    (unless (<= lsp-min-timeout t lsp-max-timeout) (errorf "timeout must be from %d to %d seconds" lsp-min-timeout lsp-max-timeout)))
  (def payload (merge args {}))
  # Globs are expanded here, under the session's policy (the tools' walk).
  (def file (args :file))
  (when (and (= action "diagnostics") file (not= file "*") (some |(string/find $ file) ["*" "?" "[" "{"]))
    (def {:targets targets :excludes excludes} (omp-path-entries file))
    (def found @[])
    (each {:base base :globs globs} targets
      (if (empty? globs)
        (array/push found base)
        (when-let [listing (try ((io :walk) base (string/join globs "\n") (string/join excludes "\n") "g" 0 (+ 1 max-diagnostic-targets))
                             ([_] nil))]
          (each e (listing :entries) (unless (e :dir) (array/push found (e :path)))))))
    (def unique (sort (distinct found)))
    (put payload :targets (take max-diagnostic-targets unique))
    (put payload :truncated (> (length unique) max-diagnostic-targets)))
  (def reply ((io :lsp) payload))
  (if (reply :apply)
    (let [applied (apply-plan (reply :apply) (reply :encoding) io)
          rows [;(if (empty? applied) [] (if (reply :commands) ["  Workspace edit:" ;(map |(string "    " $) applied)] (map |(string "  " $) applied)))
                ;(if (empty? (or (reply :commands) [])) [] ["  Executed command(s):" ;(map |(string "    " $) (reply :commands))])]]
      (string (reply :before) "\n" (string/join rows "\n") (or (reply :after) "")))
    (reply :text)))

(defn lsp-tool
  "The model's lsp tool: runs (tool/lsp ...) in the session through evaluate
  (fn [source timeout-seconds] text), like the coding tools."
  [evaluate]
  {:name "lsp" :description lsp-description :params lsp-params
   :run (fn [args]
          (evaluate (string "(tool/lsp" (string/join (seq [[k v] :pairs args] (string/format " %j %j" k v))) ")")
                    (+ 10 (or (args :timeout) lsp-default-timeout))))})
