# The rule of pa-core's `prompt_guards.rs`, for the Janet kernel: the API
# reference the prompt carries (api-help's topics, generated from the def-tool
# declarations) documents exactly the functions a session's kernel binds, and
# no text the model reads (the static prompt layers, the topics'
# introductions, each function's docstring) names a kernel function that does
# not exist or a keyword option its function refuses.

(use ./harness)
(import ../src/dsl :as dsl)
(import ../src/prompt :as prompt)
(import ../src/kernel/api_help :as api-help)
(import ../src/engine/session :as engine-session)

(def src-dir (let [m (first engine-session/default-tool-modules)] (string/slice m 0 (- (length m) (length "/tools")))))

(defn- distinct-by [f xs]
  (def seen @{})
  (filter |(unless (seen (f $)) (put seen (f $) true)) xs))

# What a default session binds: the scheduler's cell functions and every
# default tool module's def-tools (as the kernel worker collects them).
(def tools
  (distinct-by
    |($ :name)
    (mapcat |(dsl/tools-in (dofile (string $ ".janet")))
            [(string src-dir "/kernel/scheduler") ;engine-session/default-tool-modules])))

(def by-name (tabseq [t :in tools] (t :name) t))
# The kernel's own functions that are not def-tools.
(def kernel-extras {"api-help" {:named [{:name :search} {:name :limit}]}
                    "def-agent" {:rest "forms"} "def-skill" {:rest "forms"}})

(deftest every-kernel-function-is-under-a-topic
  (is= @[] (filter |(= "other" (api-help/topic-of $)) (sort (keys by-name)))))

(deftest every-topic-names-a-function-the-kernel-has
  (is= @[]
       (seq [[topic _ claimed] :in api-help/topics
             entry :in claimed
             :unless (some |(if (string/has-suffix? "-" entry) (string/has-prefix? entry $) (= entry $))
                           (keys by-name))]
         [topic entry])))

(deftest every-kernel-function-has-a-docstring
  (is= @[] (filter |(empty? (string/trim (get-in by-name [$ :doc]))) (sort (keys by-name)))))

(def name-peg ~(* (range "az" "AZ") (any (+ (range "az" "AZ" "09") (set "-/!?*<>=")))))

(defn- forms-in
  ```Every parenthesized call in `text`: [name [top-level keywords]], where
  the name is a hyphenated word (a kernel-style function name). Strings
  inside a form are skipped.```
  [text]
  (def out @[])
  (var i 0)
  (def n (length text))
  (while (< i n)
    (when (= (text i) 40)
      (when-let [m (peg/match ~(* (<- ,name-peg)) text (inc i))]
        (def name (first m))
        (when (string/find "-" name)
          # Walk the form to its close, collecting keywords at its top level.
          (var depth 1)
          (var j (+ i 1 (length name)))
          (var in-string false)
          (def kws @[])
          (while (and (< j n) (pos? depth))
            (def c (text j))
            (cond
              in-string (cond (= c 92) (++ j) (= c 34) (set in-string false))
              (= c 34) (set in-string true)
              (index-of c [40 91 123]) (++ depth)
              (index-of c [41 93 125]) (-- depth)
              (and (= c 58) (= depth 1) (index-of (get text (dec j)) [32 10]))
              (when-let [k (peg/match ~(<- (some (+ (range "az" "09") "-"))) text (inc j))]
                (array/push kws (keyword (first k)))))
            (++ j))
          (array/push out [name kws]))))
    (++ i))
  out)

(def texts
  [;(map (fn [[n t]] [(string "prompt layer " n) t]) [["core" prompt/core-layer] ["primer" prompt/primer] ["rules" prompt/rules-layer]])
   ;(map |[(string "topic " ($ 0)) ($ 1)] api-help/topics)
   ["the shell reference" api-help/shell-reference]
   ;(map |[(string "doc of " ($ :name)) ($ :doc)] tools)])

(deftest the-reference-and-the-prompt-name-only-functions-the-kernel-has
  (is= @[]
       (seq [[where text] :in texts
             [name _] :in (forms-in text)
             :unless (or (by-name name) (kernel-extras name) (in root-env (symbol name)))]
         [where name])))

(deftest the-reference-and-the-prompt-name-no-keyword-its-function-refuses
  (is= @[]
       (seq [[where text] :in texts
             [name kws] :in (forms-in text)
             :let [f (or (by-name name) (kernel-extras name))]
             # A function with a rest parameter takes what it is given.
             :when (and f (not (f :rest)))
             k :in kws
             :unless (find |(= ($ :name) k) (get f :named []))]
         [where name k])))

(deftest the-static-layers-carry-nothing-of-a-session
  (def a (prompt/build {:api-help "REF" :cwd "/first/cwd" :session-id "s1" :role :root}))
  (def b (prompt/build {:api-help "REF" :cwd "/completely/different" :session-id "s2" :role :child
                        :skills ["x"] :notes ["n"]}))
  (is= (slice (a :layers) 0 3) (slice (b :layers) 0 3))
  (each [_ text] (slice (a :layers) 0 3)
    (each marker ["/first/cwd" "s1" "working directory:" "Skills:" "Notes kept"]
      (is (not (string/find marker text)) marker))))

(deftest the-shell-topic-ends-with-what-the-built-in-shell-is
  (def page (api-help/reference tools "shell"))
  (is (string/has-suffix? (string/trim api-help/shell-reference) page))
  (is (string/find "(bash cmd" page)))

(report)
