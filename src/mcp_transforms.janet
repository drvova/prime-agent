# An MCP server's built-in result transforms (`resultTransforms` in its
# `mcpServers` entry): an ordered list applied to each `tools/call` result
# before the kernel returns it, unless the call asks for the raw result
# (`:raw true`). Each is a pure function on the result as the client shapes
# it (structured content, else the text, else the content blocks):
#   "parse-json"        a text that parses as JSON becomes that value
#   "html-to-markdown"  a text that is HTML becomes Markdown (web-read's renderer)
#   {"pick": "/ptr"}    the value at a JSON pointer; its absence is an error
#   {"maxChars": N}     a text longer than N characters is cut, with a marker

(import ./std/json :as json)
(import ./web_read :as web-read)

(def- built-ins `"parse-json", "html-to-markdown", {"pick": "/json/pointer"} and {"maxChars": N}`)

(defn- label [t]
  (case (t 0)
    :parse-json `"parse-json"`
    :html-to-markdown `"html-to-markdown"`
    :pick (string/format `{"pick": %j}` (t 1))
    :max-chars (string/format `{"maxChars": %d}` (t 1))))

(defn configured
  ```The transforms `server`'s configuration lists, in order, as [kind arg]
  tuples; none when it lists none. Raises (naming the built-ins) when
  `resultTransforms` is not a list or an entry is not a built-in.```
  [server config]
  (defn invalid [reason]
    (errorf "MCP server '%s' resultTransforms: %s; the built-ins are %s" server reason built-ins))
  (def entries (get config :resultTransforms))
  (cond
    (or (nil? entries) (= entries :null)) []
    (not (indexed? entries)) (invalid "must be a list")
    (map (fn [entry]
           (def spec (when (and (dictionary? entry) (= 1 (length entry))) (first (pairs entry))))
           (def [key value] (or spec [nil nil]))
           (cond
             (= entry "parse-json") [:parse-json]
             (= entry "html-to-markdown") [:html-to-markdown]
             (and (= (string key) "pick") (string? value) (or (empty? value) (string/has-prefix? "/" value)))
             [:pick value]
             (= (string key) "maxChars")
             (if (and (int? value) (pos? value)) [:max-chars value] (invalid "maxChars must be a positive integer"))
             (invalid (string "unknown transform " (json/encode entry)))))
         entries)))

(defn- pointer-step
  "The value under one reference token of a JSON pointer, or the `missing` marker."
  [value token missing]
  (def key (string/replace-all "~0" "~" (string/replace-all "~1" "/" token)))
  (cond
    (indexed? value)
    (let [i (and (peg/match ~(* (+ "0" (* (range "19") (any (range "09")))) -1) key) (scan-number key))]
      (if (and i (< i (length value))) (value i) missing))
    (dictionary? value)
    (let [v (get value (keyword key) (get value key missing))] (if (nil? v) missing v))
    missing))

(defn apply-transforms
  ```The value after each of `transforms` in turn. Raises with the reason a
  transform failed (the transform named as its configuration spells it).```
  [transforms value]
  (var v value)
  (def missing @{})
  (each t transforms
    (set v
         (case (t 0)
           :parse-json (if (string? v) (let [[ok parsed] (protect (json/decode v))] (if ok parsed v)) v)
           :html-to-markdown
           (if (string? v)
             (let [trimmed (string/trim v)]
               (if (and (string/has-prefix? "<" trimmed) (string/has-suffix? ">" trimmed))
                 ((web-read/html->markdown trimmed identity) :markdown)
                 v))
             v)
           :pick
           (let [tokens (if (empty? (t 1)) [] (slice (string/split "/" (t 1)) 1))
                 picked (reduce |(if (= $0 missing) missing (pointer-step $0 $1 missing)) v tokens)]
             (when (= picked missing) (errorf "%s found no value at %j" (label t) (t 1)))
             picked)
           :max-chars
           (if (string? v)
             # Characters are counted as UTF-8 lead bytes.
             (let [starts (seq [i :range [0 (length v)] :when (not= 0x80 (band (v i) 0xC0))] i)
                   limit (t 1)]
               (if (> (length starts) limit)
                 (string (string/slice v 0 (starts limit)) "\n[" (- (length starts) limit)
                         " more characters cut by " (label t) "]")
                 v))
             v))))
  v)
