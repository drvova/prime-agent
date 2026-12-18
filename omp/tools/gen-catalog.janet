# Generates omp/agent/cells/omp-catalog.janet and omp/catalog_bindings.odin from OMP's catalog.
#
#     janet omp/tools/gen-catalog.janet /path/to/oh-my-pi
#
# Run offline with the pinned Janet CLI (v1.43.1); both outputs are checked in. Sources
# (oh-my-pi, packages/catalog):
#   src/models.json                      the compact bundled catalog (decoded as
#                                        src/model-catalog-format.ts decodes it)
#   src/compat/rules/providers/*.kdl     per provider: default-model, env, base-url
#
# Covered: every provider row whose api is one of the four wire protocols spoken here
# (openai-completions and OpenRouter's chat variant, openai-responses incl. azure where
# the endpoint is concrete and the Codex dialect, anthropic-messages, google-generative-ai).
# A dialect of a protocol becomes the provider's protocol :options (api-options). Skipped:
# other apis (bedrock, cursor, vertex, ...), endpoints with placeholders (<account>,
# {location}, .invalid) and providers without an API-key variable or that need a token
# exchange (oauth-only). Compat flags are projected onto the closed vocabulary the
# protocols implement (compat-keys) and interned, like thinking configs.

(import ../agent/json :as json)

(def protocols
  {"openai-completions" "openai-chat"
   "openrouter" "openai-chat"
   "openai-responses" "openai-responses"
   "azure-openai-responses" "openai-responses"
   "openai-codex-responses" "openai-responses"
   "anthropic-messages" "anthropic-messages"
   "google-generative-ai" "gemini"})

# Protocol options of an api spoken as a dialect of a protocol (agent/protocols/*.janet).
(def api-options {"openai-codex-responses" {"codex" true}})

# Hosted web search groundings (catalog `web-search`) a protocol here runs, by the protocol
# of the model's lane: Anthropic's server tool on Messages, OpenAI's on Responses (not the
# Codex dialect, whose `codex` grounding is a separate engine).
(def web-search {"anthropic" "anthropic-messages" "openai" "openai-responses"})

# Providers whose env credential is not an API key the endpoint accepts as is. (openai-codex's
# OAuth access token is: it goes as a bearer with headers derived natively from its claims.)
(def oauth-only {"github-copilot" true "gitlab-duo" true "xai-oauth" true "qwen-portal" true})

# The compat flags each protocol module implements (OMP name -> kebab keyword).
(def chat-keys
  ["maxTokensField" "supportsDeveloperRole" "supportsStore" "supportsUsageInStreaming"
   "supportsStrictMode" "thinkingFormat" "reasoningDisableMode" "reasoningEffortMap"
   "supportsReasoningEffort" "omitReasoningEffort" "supportsReasoningParams"
   "reasoningContentField" "requiresReasoningContentForToolCalls"
   "requiresReasoningContentForAllAssistantTurns" "requiresToolResultName"
   "requiresMistralToolIds" "usesOpenAIToolCallIdLimit" "supportsSamplingParams"
   "zaiPreservedThinking" "thinkingKeep" "qwenTemplateReasoningEffort"
   "qwenPreserveThinking" "requiresAssistantAfterToolResult" "cacheControlFormat"])
(def responses-keys
  ["supportsDeveloperRole" "reasoningEffortMap" "reasoningDisableMode"
   "supportsReasoningEffort" "omitReasoningEffort" "includeEncryptedReasoning"
   "supportsReasoningSummary" "storeResponses" "supportsSamplingParams"
   "reasoningSummaryDefault"])
(def anthropic-keys
  ["disableAdaptiveThinking" "requiresThinkingEnabled" "supportsEagerToolInputStreaming"
   "supportsSamplingParams" "supportsBetweenToolsThinking" "disabledThinking"
   # Claude Code's OAuth beta profile (OMP buildClaudeCodeBetas) and cache TTL.
   "supportsContextManagement" "supportsPerMessageEffort" "supportsMidConversationToolChanges"
   "supportsTurnScopedSystem" "supportsThinkingBindingControls" "supportsLongCacheRetention"])
(def gemini-keys
  ["supportsFunctionPartId" "multimodalFunctionResponse" "requiresSkipThoughtSignature"
   "requiresSkipThoughtSignatureOnFirstFunctionCall"])
(def compat-keys {"openai-chat" chat-keys "openai-responses" responses-keys
                  "anthropic-messages" anthropic-keys "gemini" gemini-keys})
# String-valued flags whose values are a closed vocabulary: keywords in Janet.
(def enum-keys {"thinkingFormat" true "reasoningDisableMode" true "disabledThinking" true
                "cacheControlFormat" true "reasoningSummaryDefault" true})
(def thinking-keys ["mode" "efforts" "effortMap" "effortBudgets" "requiresEffort"
                    "defaultLevel" "supportsDisplay" "suppressWhenOff" "effortRouting"])

# --- small helpers -------------------------------------------------------------------------

(defn truthy?
  "Python truthiness of a decoded value: nil, false, 0 and empty collections are false."
  [v]
  (cond
    (nil? v) false
    (= v false) false
    (number? v) (not= v 0)
    (or (string? v) (buffer? v) (indexed? v) (dictionary? v)) (not (empty? v))
    true))

(defn- upper? [c] (<= 65 c 90))
(defn- lower-or-digit? [c] (or (<= 97 c 122) (<= 48 c 57)))
(defn- digit? [c] (<= 48 c 57))
(defn- word-byte? [c] (or (<= 48 c 57) (<= 65 c 90) (<= 97 c 122) (= c 95) (>= c 128)))
(defn- space? [c] (or (= c 32) (<= 9 c 13)))

(defn kebab [name]
  (def s (string/replace-all "OpenAI" "Openai" name))
  (def out @"")
  (eachp [i c] s
    (when (and (> i 0) (upper? c) (lower-or-digit? (s (- i 1))))
      (buffer/push-byte out 45))
    (buffer/push-byte out c))
  (string/ascii-lower out))

(defn- swap-dotted
  "Each `.` between two digits replaced by `p`."
  [s]
  (def out @"")
  (eachp [i c] s
    (if (and (= c 46) (> i 0) (< (+ i 1) (length s)) (digit? (s (- i 1))) (digit? (s (+ i 1))))
      (buffer/push-byte out 112)
      (buffer/push-byte out c)))
  (string out))

(defn- quoted-spans
  "The [start end] spans of the double-quoted strings in line (backslash escapes)."
  [line]
  (def spans @[])
  (var i 0)
  (def n (length line))
  (while (< i n)
    (if (= (line i) 34)
      (do
        (var j (+ i 1))
        (var close nil)
        (while (and (< j n) (nil? close))
          (def c (line j))
          (cond
            (= c 34) (set close j)
            (= c 92) (if (and (< (+ j 1) n) (not= (line (+ j 1)) 10)) (+= j 2) (set j n))
            (++ j)))
        (if close
          (do (array/push spans [i (+ close 1)]) (set i (+ close 1)))
          (++ i)))
      (++ i)))
  spans)

(defn- placeholder? [url]
  (or (some |(string/find $ url) ["<" ">" "{" "}"])
      (do
        (var hit false)
        (each at (string/find-all ".invalid" url)
          (def k (+ at 8))
          (when (or (>= k (length url)) (not (word-byte? (url k)))) (set hit true)))
        hit)))

(defn- rstrip-slash [s]
  (var n (length s))
  (while (and (> n 0) (= (s (- n 1)) 47)) (-- n))
  (string/slice s 0 n))

# --- catalog decoding (src/model-catalog-format.ts) ----------------------------------------

(def- missing (gensym))

(defn- bit-set? [word i]
  (= 1 (mod (math/floor (/ word (math/pow 2 i))) 2)))

(defn decode-catalog [path]
  (def data (json/json-decode (slurp path)))
  (def keys-list (data :keys))
  (def shapes (data :booleanShapes))
  (def nodes (data :nodes))
  (var decode nil)
  (defn fill [node out]
    (def props (node 1))
    (loop [i :range [0 (length props) 2]]
      (def value (decode (props (+ i 1))))
      (unless (= value missing) (put out (keys-list (props i)) value)))
    (eachp [i key] (shapes (node 2))
      (put out (keys-list key) (bit-set? ((node 3) (brshift i 5)) (% i 32))))
    out)
  (set decode
       (fn [value]
         (assert (not (dictionary? value)) "unexpected object value in models.json")
         (cond
           (not (indexed? value)) value
           (= (value 0) -1) missing
           (let [node (nodes (value 0))]
             (if (= (node 0) 1)
               (map decode (node 1))
               (fill node @{}))))))
  (def bases @{})
  (each [api v] (data :compat) (put bases api (decode v)))
  (def providers @{})
  (each [provider constants rows] (data :providers)
    (def common (decode constants))
    # Models in row order (a Python dict's insertion order: the order interning sees them).
    (def models @[])
    (def slot @{})
    (each row rows
      (def model (merge @{} common))
      (put model "id" (row 0))
      (fill (nodes ((row 1) 0)) model)
      (when (> (length row) 2)
        (def [removed changed] (row 2))
        (def compat (merge @{} (bases (model "api"))))
        (each key removed (put compat (keys-list key) nil))
        (eachp [k v] (decode changed) (put compat k v))
        (put model "compat" compat))
      (if-let [i (slot (row 0))]
        (put models i model)
        (do (put slot (row 0) (length models)) (array/push models model))))
    (put providers provider models))
  providers)

# --- provider rules (src/compat/rules/providers/*.kdl), line-based ------------------------

(defn strip-comment [line]
  (var quoted false)
  (var end (length line))
  (var i 0)
  (while (< i end)
    (def c (line i))
    (when (and (= c 34) (or (= i 0) (not= (line (- i 1)) 92)))
      (set quoted (not quoted)))
    (if (and (not quoted) (= c 47) (< (+ i 1) (length line)) (= (line (+ i 1)) 47))
      (set end i)
      (++ i)))
  (string/slice line 0 end))

(defn- provider-name
  "The name in a line `provider \"NAME\" ...`, else nil."
  [line]
  (when (string/has-prefix? "provider" line)
    (var i 8)
    (def n (length line))
    (def ws-start i)
    (while (and (< i n) (space? (line i))) (++ i))
    (when (and (> i ws-start) (< i n) (= (line i) 34))
      (def close (string/find "\"" line (+ i 1)))
      (when (and close (> close (+ i 1)))
        (string/slice line (+ i 1) close)))))

(defn provider-rules
  "default-model, env and base-url: the provider node's direct children."
  [rules-dir]
  (def out @{})
  (each name (sort (os/dir rules-dir))
    (when (string/has-suffix? ".kdl" name)
      (var provider nil)
      (var entry nil)
      (var depth 0)
      (each raw (string/split "\n" (slurp (string rules-dir "/" name)))
        (def line (string/trim (strip-comment raw)))
        (unless (empty? line)
          (cond
            (= depth 0)
            (do
              (set provider (provider-name line))
              (set entry (when provider
                           (or (out provider) (put out provider @{}))
                           (out provider))))
            (and (= depth 1) provider)
            (let [spans (quoted-spans line)
                  words (map (fn [[a b]] (string/slice line (+ a 1) (- b 1))) spans)
                  head (string/slice line 0 (or (find-index space? line) (length line)))]
              (cond
                (and (= head "default-model") (not (empty? words))) (put entry "default" (words 0))
                (= head "env") (put entry "env" words)
                (and (= head "base-url") (not (empty? words))) (put entry "base-url" (words 0)))))
          (def unquoted @"")
          (var at 0)
          (each [a b] (quoted-spans line)
            (buffer/push-string unquoted (string/slice line at a) "\"\"")
            (set at b))
          (buffer/push-string unquoted (string/slice line at))
          (each c unquoted
            (case c 123 (++ depth) 125 (-- depth)))))))
  out)

# --- Janet data notation -------------------------------------------------------------------

# Ordered maps: written in insertion order, like the Python dicts of the original generator.
(def- OMap @{})
(defn omap [& kvs]
  (def pairs @[])
  (loop [i :range [0 (length kvs) 2]] (array/push pairs [(kvs i) (kvs (+ i 1))]))
  (table/setproto @{:pairs pairs} OMap))
(defn- omap? [v] (and (table? v) (= (table/getproto v) OMap)))
(defn- oput [m k v] (array/push (m :pairs) [k v]) m)

(defn number-text [x]
  (assert (number? x) (string/format "not a number: %q" x))
  (if (= x (math/floor x)) (string/format "%d" x) (string/format "%.6g" x)))

(defn json-string
  "A string as Python's json.dumps(ensure_ascii=False) writes it."
  [s]
  (def out @"\"")
  (each c s
    (case c
      34 (buffer/push-string out "\\\"")
      92 (buffer/push-string out "\\\\")
      10 (buffer/push-string out "\\n")
      13 (buffer/push-string out "\\r")
      9 (buffer/push-string out "\\t")
      8 (buffer/push-string out "\\b")
      12 (buffer/push-string out "\\f")
      (if (< c 32)
        (buffer/push-string out (string/format "\\u%04x" c))
        (buffer/push-byte out c))))
  (buffer/push-string out "\"")
  (string out))

(defn jdn
  "Janet data notation for JSON-like values (strings, numbers, bools, lists, ordered maps)."
  [value]
  (cond
    (nil? value) "nil"
    (= value true) "true"
    (= value false) "false"
    (keyword? value) (string ":" value)
    (or (string? value) (buffer? value)) (json-string value)
    (number? value) (number-text value)
    (indexed? value) (string "[" (string/join (map jdn value) " ") "]")
    (omap? value)
    (string "{" (string/join (map (fn [[k v]] (string (jdn k) " " (jdn v))) (value :pairs)) " ") "}")
    (error (string/format "cannot write %q" value))))

(defn kw-map [m &opt f]
  (default f identity)
  (def out (omap))
  (each k (sort (keys m)) (oput out (keyword k) (f (m k))))
  out)

(defn project-compat [protocol compat]
  (def out (omap))
  (each key (compat-keys protocol)
    (def v (get (or compat {}) key))
    (unless (nil? v)
      (cond
        (= key "reasoningEffortMap") (when (truthy? v) (oput out (keyword (kebab key)) (kw-map v)))
        (enum-keys key) (oput out (keyword (kebab key)) (keyword v))
        (or (boolean? v) (string? v) (and (number? v) (= v (math/floor v))))
        (oput out (keyword (kebab key)) v))))
  out)

(defn wire-id [model-id mode]
  (case mode
    "fireworks"
    (let [p "accounts/fireworks/models/"]
      (string p (swap-dotted (if (string/has-prefix? p model-id) (string/slice model-id (length p)) model-id))))
    "firepass"
    (let [p "accounts/fireworks/routers/"]
      (string p (swap-dotted (if (string/has-prefix? p model-id) (string/slice model-id (length p)) model-id))))
    "cline-pass"
    (if (string/has-prefix? "cline-pass/" model-id) model-id (string "cline-pass/" model-id))
    model-id))

(defn project-thinking [thinking mode]
  (when (truthy? thinking)
    (def out (omap))
    (each key thinking-keys
      (def v (get thinking key))
      (unless (nil? v)
        (case key
          "mode" (oput out (keyword (kebab key)) (keyword v))
          "defaultLevel" (oput out (keyword (kebab key)) (keyword v))
          "efforts" (oput out :efforts (map keyword v))
          "effortMap" (oput out :effort-map (kw-map v keyword))
          "effortBudgets" (oput out :budgets (kw-map v))
          "effortRouting" (oput out :routing (kw-map v |(wire-id $ mode)))
          (when (boolean? v) (oput out (keyword (kebab key)) v)))))
    out))

(defn interner [] @{:items @[] :index @{}})
(defn intern [self value]
  (unless (nil? value)
    (def key (jdn value))
    (unless (has-key? (self :index) key)
      (put (self :index) key (length (self :items)))
      (array/push (self :items) value))
    ((self :index) key)))

(defn origin [url]
  (def m (peg/match ~(* (<- (* "http" (? "s"))) "://" (<- (some (if-not (set "/:") 1)))
                        (? (* ":" (<- (some :d)))))
                    url))
  (assert m (string "not an http(s) URL: " url))
  (def [scheme host-raw port] m)
  (def host (string/ascii-lower host-raw))
  (def default-port (if (= scheme "https") "443" "80"))
  (if (= (or port default-port) default-port)
    (string scheme "://" host)
    (string scheme "://" host ":" port)))

(defn- git-rev [ref]
  (def text
    (try
      (do
        (def proc (os/spawn ["git" "-C" ref "rev-parse" "--short=12" "HEAD"] :p
                            {:out :pipe :err :pipe}))
        (def out (ev/read (proc :out) :all))
        (ev/read (proc :err) :all)
        (os/proc-wait proc)
        (string/trim (string (or out ""))))
      ([_] "")))
  (if (empty? text) "unknown" text))

(defn- dirname [path]
  (def parts (string/split "/" path))
  (string/join (array/slice parts 0 (- (length parts) 1)) "/"))

# --- main ----------------------------------------------------------------------------------

(defn main [& args]
  (def ref (get args 1 "/workspace/omp-ref"))
  (def here (dirname (dirname (os/realpath (dyn :current-file)))))
  (def catalog (decode-catalog (string ref "/packages/catalog/src/models.json")))
  (def rules (provider-rules (string ref "/packages/catalog/src/compat/rules/providers")))
  (def rev (git-rev ref))

  (def compats (interner))
  (def thinkings (interner))
  (def providers @[])
  (def skipped @[])
  (def bindings @{})
  (defn lane-of [m] [(protocols (m "api")) (rstrip-slash (m "baseUrl"))])
  (each pid (sort (keys catalog))
    (def rule (get rules pid {}))
    (def env (let [e (rule "env")] (if (truthy? e) e @[])))
    (if (or (oauth-only pid) (empty? env))
      (array/push skipped [pid (if (empty? env) "no API-key variable" "token exchange / OAuth")])
      (do
        (def models
          (filter (fn [m]
                    (def url (m "baseUrl"))
                    (and (protocols (m "api")) (string? url)
                         (string/has-prefix? "https://" url) (> (length url) 8) (not= (url 8) 47)
                         (not (placeholder? url))))
                  (catalog pid)))
        (if (empty? models)
          (array/push skipped [pid "no model on a supported wire protocol"])
          (do
            (def lanes @{})
            (each m models (def l (lane-of m)) (put lanes l (+ 1 (get lanes l 0))))
            (def ordered (sort-by |[(- (lanes $)) ;$] (keys lanes)))
            (def primary (ordered 0))
            (def extra (array/slice ordered 1))
            # Provider default compat: the most common projected set of the primary lane.
            (def counts @{})
            (each m models
              (when (and (= (lane-of m) primary) (truthy? (m "compat")))
                (def c (intern compats (project-compat (primary 0) (m "compat"))))
                (put counts c (+ 1 (get counts c 0)))))
            (var default-compat nil)
            (each c (sort (keys counts))
              (when (or (nil? default-compat) (> (counts c) (counts default-compat)))
                (set default-compat c)))
            (def by-id (sort-by |($ "id") (array/slice models)))
            (def rows @[])
            (each m by-id
              (def lane (lane-of m))
              (def mode (get (or (m "compat") {}) "wireModelIdMode"))
              (def flags (bor (if (truthy? (m "reasoning")) 1 0)
                              (if (index-of "image" (or (m "input") [])) 2 0)))
              (def cost (or (m "cost") {}))
              (def prices (map |(get cost $ 0) ["input" "output" "cacheRead" "cacheWrite"]))
              (def prices (if (and (truthy? cost)
                                   (all |(and (number? $) (>= $ 0) (not= $ math/inf) (= $ $)) prices))
                            prices nil))
              (def compat (when (truthy? (m "compat"))
                            (intern compats (project-compat (lane 0) (m "compat")))))
              (defn positive-int [v] (when (and (number? v) (= v (math/floor v)) (> v 0)) v))
              (def row @[(m "id") (if (not= (m "name") (m "id")) (m "name"))
                         (positive-int (m "contextWindow")) (positive-int (m "maxTokens"))
                         flags prices (intern thinkings (project-thinking (m "thinking") mode))
                         (if (= compat default-compat) nil compat)
                         (if (not= lane primary) (index-of lane ordered))])
              (def wire (wire-id (let [r (m "requestModelId")] (if (truthy? r) r (m "id"))) mode))
              (when (not= wire (m "id")) (array/push row wire))
              (while (and (not (empty? row)) (nil? (last row))) (array/pop row))
              (array/push rows row))
            (def entry (omap :id pid :protocol (keyword (primary 0)) :endpoint (primary 1) :env env))
            (when (truthy? (rule "default")) (oput entry :default (rule "default")))
            (unless (nil? default-compat) (oput entry :compat default-compat))
            (def apis @{})
            (each m models (when (= (lane-of m) primary) (put apis (m "api") true)))
            (def options (seq [a :in (sort (keys apis)) :when (api-options a)] (api-options a)))
            (unless (empty? options) (oput entry :options (kw-map (options 0))))
            (unless (empty? extra) (oput entry :lanes (map (fn [[p e]] [(keyword p) e]) extra)))
            # Hosted search: [[grounding swap-model? [model ids]] ...] for groundings spoken here.
            (def groups @{})
            (each m by-id
              (def g (m "webSearch"))
              (unless (or (not= (get web-search g) (protocols (m "api"))) (api-options (m "api")))
                (def k [g (m "webSearchModel")])
                (unless (groups k) (put groups k @[]))
                (array/push (groups k) (m "id"))))
            (unless (empty? groups)
              (oput entry :web-search
                    (map (fn [[g swap]] [g swap (groups [g swap])])
                         (sort-by (fn [[g swap]] [g (if (truthy? swap) swap "")]) (keys groups)))))
            (array/push providers [entry rows])
            (each [_ endpoint] ordered
              (each name env
                (unless (bindings name) (put bindings name @{}))
                (put (bindings name) (origin endpoint) true))))))))

  (with [f (file/open (string here "/agent/cells/omp-catalog.janet") :wb)]
    (file/write f (string "# Generated by omp/tools/gen-catalog.janet from oh-my-pi " rev
                          " (packages/catalog); do not edit.\n"))
    (file/write f "# Rows: [id name? context max-output flags(1 reasoning, 2 image) cost? thinking? compat? lane? wire-id?]\n")
    (file/write f "# cost [input output cache-read cache-write] $/M; thinking and compat index the interned lists;\n")
    (file/write f "# a row without compat uses its provider's :compat; lane indexes :lanes + 1 (0 = the provider's own).\n")
    (file/write f "# :web-search [[grounding swap-model ids] ...]: models with hosted web search (OMP web-search, web-search-model).\n")
    (file/write f "# Quoted data, loaded as a module (agent/MODULES), so workers and images carry it too.\n")
    (file/write f (string "(def omp-catalog-data\n '{:source " (jdn (string "oh-my-pi " rev)) "\n"))
    (file/write f " :compat [\n")
    (each c (compats :items) (file/write f (string "  " (jdn c) "\n")))
    (file/write f " ]\n :thinking [\n")
    (each t (thinkings :items) (file/write f (string "  " (jdn t) "\n")))
    (file/write f " ]\n :providers [\n")
    (each [p rows] providers
      (def head (jdn p))
      (file/write f (string "  " (string/slice head 0 -2) " :models [\n"))
      (each row rows (file/write f (string "   " (jdn row) "\n")))
      (file/write f "  ]}\n"))
    (file/write f (string " ]\n :skipped " (jdn skipped) "})\n")))

  (with [f (file/open (string here "/catalog_bindings.odin") :wb)]
    (file/write f "package main\n\n")
    (file/write f (string "// Generated by omp/tools/gen-catalog.janet from oh-my-pi " rev "; do not edit.\n"))
    (file/write f "// Each provider key variable OMP's catalog declares (rules/providers/*.kdl `env`), bound to\n")
    (file/write f "// the origins of the endpoints of the providers declaring it (credentials.odin).\n")
    (file/write f "CATALOG_BINDINGS := [?][2]string {\n")
    (each name (sort (keys bindings))
      (each o (sort (keys (bindings name)))
        (file/write f (string "\t{\"" name "\", \"" o "\"},\n"))))
    (file/write f "}\n"))
  (eprintf "providers %d, compat sets %d, thinking configs %d, skipped %d"
           (length providers) (length (compats :items)) (length (thinkings :items)) (length skipped)))
