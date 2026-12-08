# Code as the extension API.
#
# Tools, skills, reusable subagents and event sources are Janet definitions.
# Each macro expands to a plain `def` of a self-describing struct, so an
# environment *is* the registry: `tools-in` walks bindings, the kernel binds
# what it finds into a session's sandbox, and docs and JSON Schemas are
# generated from the same declaration the call contract checks.
#
#   (def-tool fs-read
#     "Read a text file."
#     {:effect :read}
#     [path :string &named start [:integer 1] limit [:maybe :integer]]
#     (slurp-lines (scope-path (ctx :scope) path) start limit))
#
# The body sees `ctx`, the call context of the session that bound the tool:
#   {:scope <session scope> :policy (fn [call] true-or-refusal) ...services}

(import ./std/json :as json)

(def effects
  "Effect classes a tool declares; the call policy decides per class."
  [:pure :read :write :exec :net :spawn :state])

(json/defschema tool-options-spec
  [:object {:effect [:enum ;effects] :ctx [:opt :any] :returns [:opt :any]} :closed])

# ------------------------------------------------------------------
# Parameter lists

(defn- parse-params
  ```Split `[a :string b [:opt :integer] & rest]`, with `&opt` (the
  positional parameters after it may be left out) or `&named`, into
  positional, named and rest parameter descriptions.```
  [who params]
  (def positional @[])
  (def named @[])
  (var rest nil)
  (var mode :positional)
  (var i 0)
  (while (< i (length params))
    (def p (params i))
    (cond
      (= p '&named) (set mode :named)
      (= p '&opt) (set mode :optional)
      (= p '&) (do (set rest (params (inc i))) (++ i))
      (symbol? p)
      (let [nxt (get params (inc i))
            has-spec (and (not (nil? nxt)) (not (symbol? nxt)))
            raw (if has-spec nxt :any)
            # A named spec [:spec default] carries its default as second item.
            [spec dflt] (if (and (= mode :named) (indexed? raw) (= 2 (length raw))
                                 (not (index-of (first raw) [:array :maybe :opt :enum :or :map :tuple :object :pred])))
                          [(first raw) (raw 1)]
                          [raw nil])]
        (when has-spec (++ i))
        (array/push (if (= mode :named) named positional)
                    (if (= mode :optional)
                      {:name (keyword p) :sym p :spec spec :default dflt :optional true}
                      {:name (keyword p) :sym p :spec spec :default dflt})))
      (errorf "%s: bad parameter %v" who p))
    (++ i))
  {:positional positional :named named :rest rest})

(defn- spec-label [spec]
  (cond (keyword? spec) (string spec)
        (indexed? spec) (string/format "%j" spec)
        (dictionary? spec) "object"
        "any"))

(defn signature
  "A call signature line for a tool, in the syntax a cell uses to call it."
  [tool]
  (def parts @[(tool :name)])
  (each p (tool :positional) (array/push parts (if (p :optional) (string "[" (p :name) "]") (string (p :name)))))
  (each p (tool :named)
    (array/push parts (string ":" (p :name) " "
                              (if (nil? (p :default)) (spec-label (p :spec))
                                (string/format "%j" (p :default))))))
  (when (tool :rest) (array/push parts (string "& " (tool :rest))))
  (string "(" (string/join parts " ") ")"))

(defn tool-doc
  "Concise documentation for a tool: signature, then its docstring."
  [tool]
  (string (signature tool) "\n  " (string/replace-all "\n" "\n  " (tool :doc))))

(defn tool-json-schema
  "A tool's input as a JSON Schema object, for native tool-calling APIs."
  [tool]
  (def fields @{})
  (each p (tool :positional) (put fields (p :name) (if (p :optional) [:opt (p :spec)] (p :spec))))
  (each p (tool :named) (put fields (p :name) [:opt (p :spec)]))
  {:name (tool :name) :description (tool :doc)
   :input_schema (json/json-schema (table/to-struct fields))})

# ------------------------------------------------------------------
# Call contract

(defn- conform-arg [tool p v]
  (unless (or (= (p :spec) :any) (and (nil? v) (not (nil? (p :default)))))
    (when-let [errs (json/validate (p :spec) v)]
      (errorf "%s: %s %s" (tool :name) (p :name)
              (string/join (map |(string/replace "value: " "" $) errs) "; ")))))

(defn- render-arg [x]
  (def s (string/format "%q" x))
  (if (> (length s) 120) (string (string/slice s 0 117) "...") s))

(defn- render-call [tool args]
  (string "(" (string/join [(tool :name) ;(map render-arg args)] " ") ")"))

(defn check-call
  ```Check `args` against a tool's contract before it runs. Returns the
  argument list for its implementation, or raises naming the problem:
  a wrong number of arguments, an unknown or repeated keyword, a keyword
  without a value, or a value its spec refuses.```
  [tool args]
  (def npos (length (tool :positional)))
  (def nreq (count |(not ($ :optional)) (tool :positional)))
  (def named (tool :named))
  (if (tool :rest)
    (do
      (when (< (length args) npos)
        (errorf "%s: expected at least %d arguments, got %d" (tool :name) npos (length args)))
      (eachp [i p] (tool :positional) (conform-arg tool p (args i)))
      [;(slice args 0 npos) (tuple/slice args npos)])
    (do
      # Positional arguments end at the first keyword naming a declared option.
      (def kw-start
        (or (find-index (fn [a] (and (keyword? a) (find |(= ($ :name) a) named))) args)
            (length args)))
      (def given-pos (slice args 0 (min kw-start (length args))))
      (when (and (> (length given-pos) npos) (keyword? (get given-pos npos)))
        (errorf "%s: unknown option %v" (tool :name) (get given-pos npos)))
      (unless (<= nreq (length given-pos) npos)
        (if (= nreq npos)
          (errorf "%s: expected %d argument%s, got %d" (tool :name) npos (if (= npos 1) "" "s")
                  (length given-pos))
          (errorf "%s: expected %d to %d arguments, got %d" (tool :name) nreq npos (length given-pos))))
      (def seen @{})
      (var i kw-start)
      (while (< i (length args))
        (def k (args i))
        (unless (keyword? k) (errorf "%s: expected an option keyword, got %j" (tool :name) k))
        (unless (find |(= ($ :name) k) named) (errorf "%s: unknown option %v" (tool :name) k))
        (when (seen k) (errorf "%s: option %v given twice" (tool :name) k))
        (when (>= (inc i) (length args)) (errorf "%s: option %v needs a value" (tool :name) k))
        (put seen k (args (inc i)))
        (+= i 2))
      (eachp [i p] (tool :positional)
        (when (< i (length given-pos)) (conform-arg tool p (given-pos i))))
      (each p named
        (def v (seen (p :name)))
        (unless (nil? v) (conform-arg tool p v)))
      [;given-pos ;(map |($ :default) (slice (tool :positional) (length given-pos)))
       ;(map |(let [v (seen ($ :name))] (if (nil? v) ($ :default) v)) named)])))

(defn bind-tool
  ```Bind a tool to a call context, returning the function a cell calls.
  Every call checks the contract, then asks the context's call policy
  (fn [{:tool :effect :args :call}] -> true | refusal-string) before running.```
  [tool ctx]
  (def policy (or (ctx :policy) (fn [_] true)))
  (def impl (tool :impl))
  (fn [& args]
    (def impl-args (check-call tool args))
    (def verdict (policy {:tool (tool :name) :effect (tool :effect) :args args
                          :call (render-call tool args)}))
    (unless (= verdict true)
      (error (if (string? verdict) verdict (string "refused: " (render-call tool args)))))
    (impl ctx ;impl-args)))

# ------------------------------------------------------------------
# Definition macros

(defmacro def-tool
  ```Define a tool: name, docstring, optional options map
  ({:effect :read|:write|:exec|:net|:spawn|:state|:pure, :ctx sym}), a parameter
  vector, and a body that sees the call context as `ctx` (or :ctx's symbol).

  Parameters: `name spec` pairs (spec optional, default :any); after `&named`,
  keyword options whose spec may be `[spec default]`; `& rest` takes the rest.```
  [name doc & more]
  (def [opts params body]
    (if (dictionary? (first more))
      [(first more) (more 1) (slice more 2)]
      [{} (first more) (slice more 1)]))
  (unless (string? doc) (errorf "def-tool %s: docstring required" name))
  (unless (indexed? params) (errorf "def-tool %s: parameter vector required" name))
  (tool-options-spec! (merge {:effect :pure} opts))
  (def ps (parse-params (string name) params))
  (def ctx-sym (or (opts :ctx) 'ctx))
  (def syms [;(map |($ :sym) (ps :positional)) ;(map |($ :sym) (ps :named))
             ;(if (ps :rest) [(ps :rest)] [])])
  (def strip |(map (fn [p] {:name (p :name) :spec (p :spec) :default (p :default) :optional (p :optional)}) $))
  ~(def ,name ,doc
     {:kind :tool
      :name ,(string name)
      :doc ,doc
      :effect ,(get opts :effect :pure)
      :positional ',(tuple/slice (strip (ps :positional)))
      :named ',(tuple/slice (strip (ps :named)))
      :rest ,(when (ps :rest) (string (ps :rest)))
      :impl (fn ,(symbol "tool:" name) [,ctx-sym ,;syms] ,;body)}))

(json/defschema agent-config-spec
  [:object {:model [:opt :string]
            :reach [:opt [:enum :full :read-only :web :worktree]]
            :tools [:opt [:array :string]]
            :max-turns [:opt :integer]
            :effort [:opt [:enum :low :medium :high]]}
   :closed])

(defmacro def-skill
  ```Define a skill: Janet forms loaded into a session's environment when the
  skill is enabled. The forms are kept as data and evaluated by the kernel in
  the session's sandbox, so a skill can define only what a cell could.```
  [name doc & forms]
  (unless (string? doc) (errorf "def-skill %s: docstring required" name))
  ~(def ,name ,doc
     {:kind :skill :name ,(string name) :doc ,doc :forms ',(tuple/slice forms)}))

(defmacro def-agent
  ```Define a reusable subagent: docstring, config
  ({:model :reach :tools :max-turns :effort}), an argument vector and a body
  that returns the child's task prompt.

      (def-agent reviewer "Reviews a diff." {:reach :read-only} [diff]
        (string "Review this diff:\n" diff))```
  [name doc config args & body]
  (unless (string? doc) (errorf "def-agent %s: docstring required" name))
  (agent-config-spec! config)
  ~(def ,name ,doc
     {:kind :agent :name ,(string name) :doc ,doc :config ,config
      :arity ,(length args)
      :prompt (fn ,(symbol name "-prompt") ,args ,;body)}))

(json/defschema source-spec
  [:object {:kind [:enum :timer :watch :webhook]
            :every [:opt :string]
            :at [:opt :string]
            :path [:opt :string]
            :port [:opt :integer]
            :route [:opt :string]}
   :closed])

(defmacro def-source
  ```Define an event source: docstring, its spec ({:kind :timer :every "5m"},
  {:kind :watch :path "src"}, {:kind :webhook :route "/hook"}) and a handler
  taking the event.```
  [name doc spec args & body]
  (unless (string? doc) (errorf "def-source %s: docstring required" name))
  (source-spec! spec)
  ~(def ,name ,doc
     {:kind :source :name ,(string name) :doc ,doc :spec ,spec
      :handler (fn ,(symbol name "-handler") ,args ,;body)}))

# ------------------------------------------------------------------
# Environment as registry

(defn defs-in
  "Every definition of `kind` (:tool :skill :agent :source) bound in `env`, by name."
  [env kind]
  (def out @[])
  (var e env)
  (while e
    (eachp [k b] e
      (when (and (symbol? k) (table? b) (dictionary? (b :value)) (= ((b :value) :kind) kind))
        (array/push out (b :value))))
    (set e (table/getproto e)))
  (sort-by |($ :name) (distinct out)))

(defn tools-in "Tools bound in `env`." [env] (defs-in env :tool))
