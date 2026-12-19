# OMP's ast_grep and ast_edit (agent/ast.janet over treesitter.odin): structural search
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
  (def reply (eval-in-session s code))
  (assert (reply :ok) (string code " => " (reply :error)))
  (reply :value))
(defn failure [s code]
  (def reply (eval-in-session s code))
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
  (def tools (coding-tools (session-evaluator tool-session)))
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
  # Syntax rules of the edit tool (coding-tools.janet over the "syntax" capability's tree),
  # cases from crates/ast block.rs: the block a hashline `N*` locator names ("ok" then
  # "START END" or "-" per line), and the boundary lines an edit preview adds.
  (value s `(def syntax-io {:syntax (fn [path text lines] (cap/call "syntax" path text lines))})`)
  (defn spans [path code & lines]
    (value s (string/format ``(if-let [found (syntax-blocks syntax-io %j %j %j)]
                                (string/join ["ok" ;(map |(if $ (string/join (map string $) " ") "-") found)] "\n")
                                "none")`` path code (array ;lines))))
  (defn bounds [path code & ranges]
    (def spans (map |(map scan-number (string/split "-" $)) ranges))
    (value s (string/format ``(if-let [found (syntax-bounds syntax-io %j %j %j)]
                                (string "ok\n" (string/join (map string found) " "))
                                "none")`` path code spans)))
  (assert (= "none" (spans "x.unknownext" "function x() {\n}\n" 1)))
  (when (have? "typescript")
    (def ts "function x() {\n  if (y) {\n  }\n}\n")
    (assert (= "ok\n2 3\n1 4\n-\n-\n-" (spans "x.ts" ts 2 1 3 99 0)) "inner if, function, closer, out of range")
    (assert (= "ok\n-" (spans "x.ts" "function x() {\n\n  return 1;\n}\n" 2)) "blank line")
    (assert (= "ok\n2 5" (spans "x.ts" "const a = 1;\n/** Docs. */\nexport function f() {\n  work();\n}\n" 2)) "doc comment opens its declaration")
    (assert (= "ok\n1 3" (spans "x.ts" "/**\n * @license MIT\n */\n\nimport { a } from \"a\";\n" 1)) "a header comment keeps its own span")
    (assert (= "ok\n1 1" (spans "x.ts" "/// <reference types=\"node\" />\nimport { a } from \"a\";\n" 1)))
    (def ts-fn "function outer() {\n  const a = 1;\n  const b = 2;\n  const c = 3;\n  return a + b + c;\n}\nafter();\n")
    (assert (= "ok\n6" (bounds "x.ts" ts-fn "1-1")))
    (assert (= "ok\n1" (bounds "x.ts" ts-fn "6-6")))
    (assert (= "ok\n" (bounds "x.ts" ts-fn "3-4")))
    (assert (= "ok\n" (bounds "x.ts" ts-fn "1-7")))
    (assert (= "none" (bounds "b.ts" "function broken() {\n  if (y) {\n" "1-1")) "a syntax error falls back to the bracket scan"))
  (when (have? "python")
    (assert (= "ok\n2 3" (spans "g.py" "x = 1\ndef greet():\n    return 1\n" 2)))
    (assert (= "ok\n3 4" (spans "f.py" "def f(xs):\n    total = 0\n    for x in xs:\n        total += x\n    return total\n" 3)))
    (assert (= "ok\n2 3" (spans "f.py" "def f(x):\n    if x:\n        return 1\n    y = 2\n    return y\n" 2)) "a leading statement leaves its siblings")
    (assert (= "ok\n4" (bounds "g.py" "def greet(name):\n    a = 1\n    b = 2\n    return a + b\n" "1-1")))
    # The tree is bounded (16 MB) as it is written: a larger one is "none" (no grammar).
    (assert (= "6852292" (value s `(length (cap/call "syntax" "big.py" (string/repeat "a=1\n" 20000) "1-20000"))`)))
    (assert (= "none" (value s `(cap/call "syntax" "big.py" (string/repeat "a=1\n" 60000) "1-60000")`))))
  (when (have? "go")
    (assert (= "ok\n4 6\n3 9" (spans "x.go" "package p\n\nfunc f() error {\n\tif err := step(); err != nil {\n\t\treturn err\n\t}\n\tother()\n\treturn nil\n}\n" 4 3))))
  (when (have? "rust")
    (assert (= "ok\n3 6" (spans "x.rs" "mod m {\n   impl S {\n      #[napi]\n      fn f(&self) -> u32 {\n         1\n      }\n   }\n}\n" 3)) "an outer attribute opens its item")
    (assert (= "ok\n1 6" (spans "x.rs" "#[derive(Debug)]\n/// Docs.\n#[serde(default)]\nstruct S {\n    x: u32,\n}\n\nfn next() {}\n" 1)))
    (assert (= "ok\n1 6" (spans "x.rs" "/// Docs.\n#[derive(Debug)]\n#[serde(default)]\nstruct S {\n    x: u32,\n}\n\nfn next() {}\n" 1)))
    (assert (= "ok\n2 2" (spans "x.rs" "#[derive(Debug)]\n#[serde(default)]\nstruct S {\n    x: u32,\n}\n" 2)) "a later attribute stays one line")
    (assert (= "ok\n1 1" (spans "x.rs" "// Note.\nfn f() {\n    work();\n}\n" 1))))
  (when (have? "markdown")
    (def md "# H1\nintro\n\n## H2 alpha\nbody a\nmore a\n\n### H3 deep\ndeep body\n\n## H2 beta\nbody b\n")
    (assert (= "ok\n4 10\n8 10\n1 12\n-" (spans "plan.md" md 4 8 1 3)) "heading sections"))

  # Hashline block locators and the post-edit preview in a session.
  (defn hl-edit [path & ops]
    (value s (string/format "(with-dyns [:omp-edit-mode :hashline] (tool/read %j) (tool/edit :input %j))" path
                            (string "[" path "#" (native/hashline-tag (file path)) "]\n" (string/join ops "\n")))))
  (defn hl-failure [path & ops]
    (failure s (string/format "(with-dyns [:omp-edit-mode :hashline] (tool/edit :input %j))"
                              (string "[" path "#" (native/hashline-tag (file path)) "]\n" (string/join ops "\n")))))
  (def PY "import os\n\n\ndef load(path):\n    with open(path) as f:\n        data = f.read()\n    return data\n\n\ndef save(path, data):\n    with open(path, 'w') as f:\n        f.write(data)\n")
  (when (have? "python")
    # The bench cases (omp/bench/tasks.janet `edit-cases`), with OMP's result texts.
    (put-file "m.py" PY)
    (def block-edit (hl-edit "m.py" "PUT 10*:" "+def save(path, data):" "+    open(path, 'w').write(data)"))
    (assert (= (string "[m.py#" (native/hashline-tag (file "m.py")) "]\nPUT 10*: → resolved lines 10-12 (3 lines)\n9:\n10:def save(path, data):\n11:    open(path, 'w').write(data)")
               block-edit) block-edit)
    (put-file "m.py" PY)
    (def cut (hl-edit "m.py" "CUT 1.=3"))
    (assert (string/has-suffix? "]\n1:def load(path):\n2:    with open(path) as f:\n3:        data = f.read()\n4:    return data" cut) cut)
    (put-file "m.py" PY)
    (hl-edit "m.py" "CUT 1.=1 @imp" "CUT 4* @fn" "PUT <1 @fn" "PUT >$ @imp")
    (assert (= "def load(path):\n    with open(path) as f:\n        data = f.read()\n    return data\n\n\n\n\ndef save(path, data):\n    with open(path, 'w') as f:\n        f.write(data)\nimport os\n"
               (file "m.py")) "a block cut into a register and pasted at the head")
    (put-file "m.py" PY)
    (def after-block (hl-edit "m.py" "PUT >4*:" "+" "+" "+def peek(path):" "+    return path"))
    (assert (string/has-prefix? "[m.py#" after-block))
    (assert (string/find "\nPUT >4*: → resolved lines 4-7 (4 lines); body lands after line 7\n" after-block) after-block)
    (assert (string/find "    return data\n\n\ndef peek(path):\n    return path\n\n\ndef save" (file "m.py")))
    (put-file "m.py" PY)
    (assert (= "line 1: `PUT 6*:` resolved a single-line block — line 6 is a bare statement, not the opening line of a multi-line construct. For only this statement use `PUT 6:`. The nearest enclosing multi-line block begins at line 5 and ends at line 6; use `PUT 5*:` to target it."
               (hl-failure "m.py" "PUT 6*:" "+x")))
    (assert (= "line 1: Line 8 is blank; no syntactic block can begin there. The next multi-line block begins at line 10 and ends at line 12. Retry `PUT 10*:`.\n\n 6:        data = f.read()\n 7:    return data\n*8:\n 9:\n 10:def save(path, data):"
               (hl-failure "m.py" "PUT 8*:" "+x")))
    (assert (= "line 1: `CUT 7*` resolved a single-line block — line 7 is a bare statement, not the opening line of a multi-line construct. For only this statement use `CUT 7`. The nearest enclosing multi-line block begins at line 4 and ends at line 7; use `CUT 4*` to target it."
               (hl-failure "m.py" "CUT 7* @r")))
    (assert (= PY (file "m.py")) "refused edits leave the file"))
  (when (have? "markdown")
    (def MD "# Title\n\n- item one\n- item two\n\n## Section\n\nBody text.\n")
    (put-file "d.md" MD)
    (def plus (hl-edit "d.md" "PUT >4:" "+- item three" "+" "++ plus line"))
    (assert (string/has-suffix? "]\n3:- item one\n4:- item two\n5:- item three\n6:\n7:+ plus line\n8:\n9:## Section\n10:\n11:Body text." plus) plus)
    (put-file "d.md" MD)
    (def bullet (value s `(tool/edit "d.md" :old_string "- item two\n" :new_string "- item two\n- item three\n")`))
    (assert (= "[d.md]\n3:- item one\n4:- item two\n5:- item three\n6:\n7:## Section\n…\n9:Body text." bullet) bullet)
    (put-file "d.md" MD)
    (hl-edit "d.md" "PUT 6*:" "+## Renamed" "+" "+New body.")
    (assert (= "# Title\n\n- item one\n- item two\n\n## Renamed\n\nNew body.\n" (file "d.md")) "a heading block runs to the section's end"))
  (print "ast fixtures passed"))
