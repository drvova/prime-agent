# OMP's ast_grep and ast_edit (agent/omp-ast.janet over treesitter.odin): structural search
# and rewrite per language, metavariables, paging, errors, and the model tools.
# Grammars are loaded at run time (OMP_GRAMMAR_PATH); a language without one is skipped,
# unless OMP_TEST_REQUIRE_GRAMMARS=yes (CI) makes its absence a failure.

(def available (tabseq [l :in (native/ast-languages)] l true))
(def required (= "yes" (os/getenv "OMP_TEST_REQUIRE_GRAMMARS")))
(defn have? [& langs]
  (def missing (filter |(not (available $)) langs))
  (when (and required (not (empty? missing)))
    (errorf "no tree-sitter grammar for %s (OMP_GRAMMAR_PATH)" (string/join missing ", ")))
  (when (not (empty? missing)) (eprint "ast: skipping " (string/join missing ", ") ": no grammar"))
  (empty? missing))

(def root (string (or (os/getenv "TMPDIR") "/tmp") "/omp-ast-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
(defn remove-tree [p]
  (when (= :directory (os/lstat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/lstat p) (os/rm p)))
(defn put-file [name text]
  (def parts (string/split "/" name))
  (var dir root)
  (each part (slice parts 0 -2) (set dir (string dir "/" part)) (os/mkdir dir))
  (spit (string root "/" name) text))
(defn file [name] (string (slurp (string root "/" name))))

(defn value [s code]
  (def reply (eval-cell s code))
  (assert (reply :ok) (string code " => " (reply :error)))
  (reply :value))
(defn failure [s code]
  (def reply (eval-cell s code))
  (assert (not (reply :ok)) (string code " should fail: " (reply :value)))
  (reply :error))
(defn check [s code expected]
  (def got (value s code))
  (assert (= expected got) (string code "\n=> " got "\nexpected\n" expected)))

(defer (remove-tree root)
  (os/mkdir root)
  (put-file "ts/app.ts" "function greet(name: string): string {\n  console.log(\"hi\", name);\n  return name;\n}\nconst x = greet(\"a\");\nif (x == x) { console.log(x); }\n")
  (put-file "ts/util.js" "export function add(a, b) {\n  return a + b;\n}\nconsole.log(add(1, 2));\n")
  (put-file "py/main.py" "def add(a, b):\n    print(a, b)\n    if a == a:\n        return a + b\n    return add(b,\n               a)\n")
  (put-file "rs/lib.rs" "fn main() {\n    let v = vec![1, 2];\n    println!(\"{}\", v.len());\n    let y = v.iter().map(|x| x + 1).count();\n}\n")
  (put-file "go/main.go" "package main\n\nimport \"fmt\"\n\nfunc main() {\n\tx := 1\n\tfmt.Println(x, 2)\n}\n")
  (put-file "c/m.c" "#include <stdio.h>\nint main(void) {\n  printf(\"%d\\n\", 1);\n  return 0;\n}\n")
  (put-file "data/conf.json" "{\n  \"name\": \"omp\",\n  \"version\": \"1.0\",\n  \"nested\": {\"name\": \"inner\"}\n}\n")
  (put-file "node_modules/dep/index.js" "console.log(1);\n")

  (def s (open-eval-session :timeout 20 :limits {:root root :access :write}))

  # TypeScript and JavaScript: $$$ captures, a repeated variable, grouped and flat output.
  (when (have? "typescript" "javascript")
    (check s `(tool/ast_grep "console.log($$$A)" :path "ts")`
           "# ts/\n## app.ts\n*2|console.log(\"hi\", name)\n  meta: A=[\"hi\", ,, name]\n*6|console.log(x)\n  meta: A=[x]\n## util.js\n*4|console.log(add(1, 2))\n  meta: A=[add(1, 2)]")
    (check s `(tool/ast_grep "console.log($$$A)" :path "ts/app.ts")`
           "*2|console.log(\"hi\", name)\n  meta: A=[\"hi\", ,, name]\n*6|console.log(x)\n  meta: A=[x]")
    (check s `(tool/ast_grep "$A == $A" :path "ts")` "# ts/\n## app.ts\n*6|x == x\n  meta: A=x")
    (check s `(tool/ast_grep "function $F($$$P): $T { $$$B }" :path "ts/app.ts")`
           "*1|function greet(name: string): string {\n 2|  console.log(\"hi\", name);\n 3|  return name;\n 4|}\n  meta: B=[console.log(\"hi\", name);, return name;], F=greet, P=[name: string], T=string")
    # node_modules is left out unless a glob names it.
    (assert (not (string/find "node_modules" (value s `(tool/ast_grep "console.log($$$A)")`))))
    (assert (string/find "index.js" (value s `(tool/ast_grep "console.log($$$A)" :path "node_modules/**/*.js")`)))
    # An explicit language searches the files it parses (.js as TypeScript), not others.
    (check s `(tool/ast_grep "console.log($A)" :path "ts;py" :lang "ts")`
           "# ts/\n## app.ts\n*6|console.log(x)\n  meta: A=x\n## util.js\n*4|console.log(add(1, 2))\n  meta: A=add(1, 2)")
    (def tag (native/hashline-tag (file "ts/app.ts")))
    (check s `(with-dyns [:omp-edit-mode :hashline] (tool/ast_grep "greet($A)" :path "ts/app.ts"))`
           (string "[ts/app.ts#" tag "]\n*5:greet(\"a\")\n  meta: A=\"a\""))
    # Paging: skip and the limit notice.
    (put-file "page/many.ts" (string/join (map |(string "f(" $ ");") (range 60)) "\n"))
    (def first-page (value s `(tool/ast_grep "f($N)" :path "page")`))
    (assert (string/has-suffix? "\n\nResult limit reached; narrow path or use skip=50 for the next page." first-page) first-page)
    (def second (value s `(tool/ast_grep "f($N)" :path "page" :skip 50)`))
    (assert (string/has-prefix? "# page/\n## many.ts\n*51|f(50)" second) second)
    (assert (not (string/find "limit reached" second)))
    (check s `(tool/ast_edit :ops [{:pat "console.log($$$A)" :out "logger.info($$$A)"}] :paths ["ts/util.js"])`
           "-4:1 console.log(add(1, 2))\n+4:1 logger.info(add(1, 2))\n\nApplied 1 replacement in 1 file.")
    (assert (= "export function add(a, b) {\n  return a + b;\n}\nlogger.info(add(1, 2));\n" (file "ts/util.js")))
    # Deleting with an empty template; identical edits from two rules overlap.
    (check s `(tool/ast_edit :ops [{:pat "logger.info($$$)" :out ""}] :paths ["ts/util.js"])`
           "-4:1 logger.info(add(1, 2))\n+4:1 \n\nApplied 1 replacement in 1 file.")
    (assert (= "export function add(a, b) {\n  return a + b;\n}\n;\n" (file "ts/util.js")))
    (assert (string/find "overlapping replacements detected"
                         (failure s `(tool/ast_edit :ops [{:pat "greet($A)" :out "a($A)"} {:pat "greet(\"a\")" :out "b()"}] :paths ["ts/app.ts"])`))))

  # Python: positional metavariables in a rewrite, multi-line captures re-indented.
  (when (have? "python")
    (check s `(tool/ast_grep "print($A, $$$R)" :path "py")` "# py/\n## main.py\n*2|print(a, b)\n  meta: A=a, R=[b]")
    (check s `(tool/ast_grep "$A == $A" :path "py/main.py")` "*3|a == a\n  meta: A=a")
    (check s `(tool/ast_edit :ops [{:pat "print($A, $B)" :out "log($B, $A)"} {:pat "return add($X, $Y)" :out "if ok:\n    return add($Y, $X)"}] :paths ["py"])`
           "# py/\n## main.py (2 replacements)\n-2:5 print(a, b)\n+2:5 log(b, a)\n-5:5 return add(b,\n+5:5 if ok:\n\nApplied 2 replacements in 1 file.")
    (assert (= "def add(a, b):\n    log(b, a)\n    if a == a:\n        return a + b\n    if ok:\n        return add(a, b)\n" (file "py/main.py"))
            (file "py/main.py")))

  (when (have? "rust")
    (check s `(tool/ast_grep "println!($$$A)" :path "rs")` "# rs/\n## lib.rs\n*3|println!(\"{}\", v.len())\n  meta: A=[\"{}\", ,, v, ., len, ()]")
    (check s `(tool/ast_grep "$V.iter().map($F).count()" :path "rs/lib.rs")`
           "*4|v.iter().map(|x| x + 1).count()\n  meta: F=|x| x + 1, V=v")
    # Macro arguments are token trees, not expressions.
    (check s `(tool/ast_edit :ops [{:pat "$V.len()" :out "$V.count()"}] :paths ["rs/lib.rs"])` "No replacements made")
    (check s `(tool/ast_edit :ops [{:pat "$V.iter()" :out "$V.into_iter()"}] :paths ["rs/lib.rs"])`
           "-4:13 v.iter()\n+4:13 v.into_iter()\n\nApplied 1 replacement in 1 file.")
    (assert (string/find "let y = v.into_iter().map(|x| x + 1).count();" (file "rs/lib.rs"))))

  (when (have? "go")
    # As in ast-grep, a one-argument `pkg.F(...)` pattern parses as a type conversion, so
    # calls are matched with a second argument or a statement around them.
    (check s `(tool/ast_grep "fmt.Println($A, $$$R)" :path "go")` "# go/\n## main.go\n*7|fmt.Println(x, 2)\n  meta: A=x, R=[2]")
    (check s `(tool/ast_grep "$X := $V" :path "go/main.go")` "*6|x := 1\n  meta: V=1, X=x")
    (check s `(tool/ast_edit :ops [{:pat "fmt.Println($A, $B)" :out "fmt.Printf(\"%v %v\\n\", $A, $B)"}] :paths ["go/main.go"])`
           "-7:2 fmt.Println(x, 2)\n+7:2 fmt.Printf(\"%v %v\\n\", x, 2)\n\nApplied 1 replacement in 1 file.")
    (assert (string/find "\tfmt.Printf(\"%v %v\\n\", x, 2)\n" (file "go/main.go"))))

  (when (have? "c")
    # A bare `f(x)` at the top level of C is a declaration; a literal argument makes it a call.
    (check s `(tool/ast_grep "printf(\"%d\\n\", $$$A)" :path "c/m.c")` "*3|printf(\"%d\\n\", 1)\n  meta: A=[1]")
    (check s `(tool/ast_grep "return $X;" :path "c")` "# c/\n## m.c\n*4|return 0;\n  meta: X=0"))

  # JSON: a key/value pattern is matched as a pair; a bare value metavariable is quoted, so it
  # captures a string's contents (crates/ast quote_bare_metavars).
  (when (have? "json")
    (check s `(tool/ast_grep "\"name\": $V" :path "data")`
           "# data/\n## conf.json\n*2|\"name\": \"omp\"\n  meta: V=omp\n*4|\"name\": \"inner\"\n  meta: V=inner")
    (check s `(tool/ast_edit :ops [{:pat "\"version\": $V" :out "\"version\": \"2.0\""}] :paths ["data/conf.json"])`
           "-3:3 \"version\": \"1.0\"\n+3:3 \"version\": \"2.0\"\n\nApplied 1 replacement in 1 file.")
    (assert (string/find "\"version\": \"2.0\"" (file "data/conf.json"))))

  # No match, invalid patterns, unknown languages, argument errors.
  (when (have? "python")
    (check s `(tool/ast_grep "nothing_here($A)" :path "py")` "No matches found")
    (check s `(tool/ast_grep "foo(; bar" :path "py")`
           "No matches found. Parse issues mean the query may be mis-scoped; narrow `path` before concluding absence.\nParse issues:\n- foo(; bar: py/main.py: Invalid pattern: Multiple AST nodes are detected. Please check the pattern source `foo(; bar`.")
    (check s `(tool/ast_edit :ops [{:pat "nothing_here($A)" :out "x"}] :paths ["py"])` "No replacements made"))
  (assert (string/has-prefix? "Unsupported language 'klingon'. Supported: " (failure s `(tool/ast_grep "x" :lang "klingon")`)))
  (assert (string/find "`pat` must be a non-empty pattern" (failure s `(tool/ast_grep "  ")`)))
  (assert (string/find "skip must be a non-negative number" (failure s `(tool/ast_grep "x" :skip -1)`)))
  (assert (string/find "Path not found: nope" (failure s `(tool/ast_grep "x" :path "nope")`)))
  (assert (string/find "Duplicate rewrite pattern: a" (failure s `(tool/ast_edit :ops [{:pat "a" :out "b"} {:pat "a" :out "c"}] :paths ["."])`)))
  (assert (string/find "`ops[0].pat` must be a non-empty pattern" (failure s `(tool/ast_edit :ops [{:pat "" :out "b"}] :paths ["."])`)))
  (assert (string/find "invalid field ops" (failure s `(tool/ast_edit :ops [{:pat "a"}] :paths ["."])`)))
  (assert (string/find "outside the session root" (failure s `(tool/ast_grep "x" :path "../")`)))
  (close-eval-session s)

  # An untrusted turn may search, not rewrite.
  (when (have? "python")
    (def guarded (open-eval-session :timeout 20 :limits {:root root :access :shell}))
    (put guarded :untrusted true)
    (assert (string/find "log(b, a)" (value guarded `(tool/ast_grep "log($$$)" :path "py")`)))
    (assert (string/find "refused for an untrusted turn"
                         (failure guarded `(tool/ast_edit :ops [{:pat "log($$$A)" :out "x"}] :paths ["py"])`)))
    (close-eval-session guarded))

  # The model tools: offered when a grammar is installed, run as cells of the session.
  (def tool-session (open-eval-session :timeout 20 :limits {:root root :access :write}))
  (def tools @{})
  (each t (omp-tools (session-evaluator tool-session)) (define-tool tools t))
  (if (empty? available)
    (assert (nil? (tools "ast_grep")) "no grammar, no ast tools")
    (do
      (def specs (tabseq [s :in (tool-specs tools)] (s :name) s))
      (assert (deep= @["pat"] (map string (get-in specs ["ast_grep" :parameters :required]))))
      (assert (= "array" (get-in specs ["ast_edit" :parameters :properties :ops :type])))
      (when (have? "python")
        (def found (run-tool tools {:id "a" :name "ast_grep" :arguments {:pat "log($$$A)" :path "py"}}))
        (assert (= "# py/\n## main.py\n*2|log(b, a)\n  meta: A=[b, ,, a]" (get-in found [:content 0 :text])) (get-in found [:content 0 :text]))
        (def edited (run-tool tools {:id "e" :name "ast_edit" :arguments {:ops @[@{:pat "log($A, $B)" :out "log($A)"}] :paths @["py/main.py"]}}))
        (assert (not (edited :error)) (get-in edited [:content 0 :text]))
        (assert (string/find "    log(b)\n" (file "py/main.py"))))
      (def bad (run-tool tools {:id "b" :name "ast_edit" :arguments {:ops @[] :paths @["."]}}))
      (assert (and (bad :error) (= "invalid field ops" (get-in bad [:content 0 :text]))))))
  (close-eval-session tool-session)
  (print "ast fixtures passed"))
