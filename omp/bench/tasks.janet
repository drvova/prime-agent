# Bench task sets, as data: what the model server replays and what the runner checks.
#
# A task: :steps (an array of steps, or a function of the run id), :answer (the final text),
# :check (a function of the workspace dir), and optionally :files (fixture files over the
# suite's base files), :model, :compaction (YAML lines under `compaction:`), edit-case fields.
# A step: {:tool NAME :args ARGS :expect TEXT}; string arguments may contain {TAG}, filled by
# the server with the hashline snapshot tag of the latest tool result carrying `[path#TAG]`.
# A cell step (the Rust suite) has :dialects {:scheme CODE :janet CODE} instead of :args: the
# server sends `eval` with the code of the dialect the request's eval schema describes.
# :step-by-results: the step is the number of tool results in the request (the Rust suite);
# otherwise the number of calls already issued for the run (survives compaction).

(def small-model "bench-small")
(def small-window 32768)

(defn content [ws path]
  (try (string (slurp (string ws "/" path))) ([_] nil)))

(defn step [tool args &opt expect] {:tool tool :args args :expect expect})

(defn steps-of [task run]
  (def s (task :steps))
  (if (function? s) (s run) s))

# ------------------------------------------------------------ OMP suite (omp vs native)

(def config-ini "name = bench\nmax_retries = 3\ntimeout = 30\n")
(def config-5 (string/replace "max_retries = 3" "max_retries = 5" config-ini))
(def a-py "# TODO: fix add\ndef add(a, b):\n    return a - b\n\n\ndef sub(a, b):\n    return a - b\n")
(def check-sh "grep -qx 'max_retries = 5' config.ini || { echo CHECK FAIL; exit 1; }\necho CHECK OK\n")
(def omp-base-files
  {"config.ini" config-ini "check.sh" check-sh "src/a.py" a-py
   "src/b.py" "def mul(a, b):\n    return a * b\n" "README.md" "# bench fixture\n"})

(defn big-file
  "About 6 KB of distinct lines (no repeats an agent could elide)."
  [i]
  (string/join (seq [n :range [0 80]]
                 (string/format "big%d line %03d: the quick brown fox %03d jumps over the lazy dog\n"
                                i n (% (* n 7919) 1000)))))

(defn- sub-steps [run]
  (def i (last (string/split ".c" run)))
  [(step "bash" {:command (string "sleep 1; echo child " i " > child" i ".txt; echo CHILD-" i "-OK")}
         (string "CHILD-" i "-OK"))])

(defn- par-steps [run]
  [(step "task" {:context "# Goal\nBenchmark children; each runs one scripted command."
                 :tasks (seq [i :in [1 2 3]]
                          {:name (string "Child" i) :task (string "[bench:sub:" run ".c" i "] Run the child step.")
                           :solutionSpace "Scripted: one bash call."})})
   (step "wait" {})])

(def omp-tasks
  @{"hello" {:steps [] :answer "Hello from the bench model." :check |(= (content $ "config.ini") config-ini)}
    "edit" {:steps [(step "read" {:path "config.ini"} "max_retries = 3")
                    (step "edit" {:path "config.ini" :old_string "max_retries = 3" :new_string "max_retries = 5"})
                    (step "bash" {:command "sh check.sh"} "CHECK OK")]
            :answer "Raised max_retries to 5; check.sh passes."
            :check |(= (content $ "config.ini") config-5)}
    "multi" {:steps [(step "grep" {:pattern "TODO" :path "src"} "a.py")
                     (step "read" {:path "src/a.py"} "return a - b")
                     (step "edit" {:path "src/a.py" :old_string "def add(a, b):\n    return a - b"
                                   :new_string "def add(a, b):\n    return a + b"})
                     (step "edit" {:path "config.ini" :old_string "max_retries = 3" :new_string "max_retries = 5"})
                     (step "write" {:path "NOTES.md" :content "Fixed add; raised max_retries.\n"})
                     (step "glob" {:path "src/*.py"} "b.py")
                     (step "bash" {:command "sh check.sh && grep -q 'return a + b' src/a.py && grep -c '^def ' src/a.py && echo PASSED"}
                           "PASSED")]
             :answer "Fixed add, raised max_retries, wrote NOTES.md."
             :check |(and (= (content $ "config.ini") config-5)
                          (= (content $ "src/a.py") (string/replace "return a - b" "return a + b" a-py))
                          (= (content $ "NOTES.md") "Fixed add; raised max_retries.\n"))}
    # Second prompt of the resume scenario (`-c`): the edit run's change must be visible.
    "resume" {:steps [(step "read" {:path "config.ini"} "max_retries = 5")] :answer "Still 5."
              :check |(= (content $ "config.ini") config-5)}
    # Compaction: 10 x ~6 KB reads on the 32k-window model; OMP's asynchronous (speculative)
    # compaction off, so both agents compact synchronously before the next request.
    "compact" {:compaction "  asyncEnabled: false\n"
               :steps (seq [i :range [1 11]] (step "read" {:path (string "big" i ".txt")} (string "big" i " line 079")))
               :answer "Read all ten files." :model small-model
               :files (tabseq [i :range [1 11]] (string "big" i ".txt") (big-file i))
               :check |(= (content $ "big1.txt") (big-file 1))}
    # Parallel subagents: the children are the `sub` task, tagged RUN.cN.
    "par" {:steps par-steps :answer "All three children finished."
           :check (fn [ws] (all |(= (content ws (string "child" $ ".txt")) (string "child " $ "\n")) [1 2 3]))}
    "sub" {:steps sub-steps :answer "Child done." :check (fn [_] true)}
    # Probe (not in the default --tasks): a model calling `ask` in print mode, where nobody
    # can answer. OMP does not offer ask under -p; run with `--only tasks --tasks probe-ask`.
    "probe-ask" {:steps [(step "ask" {:html (string `<form><p>Pick one</p><lbl><input type="radio" name="q" value="a">a</lbl>`
                                                    `<lbl><input type="radio" name="q" value="b">b</lbl></form>`)})]
                 :answer "Asked." :check (fn [_] true)}})
(put omp-tasks "compact-async" (put (merge (omp-tasks "compact")) :compaction nil))
(def omp-task-order ["hello" "edit" "multi"])
(defn sub-step-expect [run] (((sub-steps run) 0) :expect))

# ------------------------------------------------------------ edit cases
# Each case: [mode name path before args after]: a file, a read, one scripted edit call, the
# bytes the file must end with. `:same` means the call must be refused and the file left
# unchanged. Replace mode: edit(path, old_string, new_string[, replace_all]). Hashline mode:
# edit(input) with a `[PATH#TAG]` section; the server fills {TAG}.

(def- PY "import os\n\n\ndef load(path):\n    with open(path) as f:\n        data = f.read()\n    return data\n\n\ndef save(path, data):\n    with open(path, 'w') as f:\n        f.write(data)\n")
(def- REPEAT "alpha = 1\nbeta = alpha + 1\ngamma = alpha * 2\n")
(def- CRLF "first line\r\nsecond line\r\nthird line\r\n")
(def- UTF "名前 = \"テスト\"\nemoji = \"🙂\"\ncafé = 1\n")
(def- NOEOL "one\ntwo\nthree")
(def- TABS "func main() {\n\tif x {\n\t\treturn 1\n\t}\n}\n")
(def- MD "# Title\n\n- item one\n- item two\n\n## Section\n\nBody text.\n")
(def- SAVE-OLD "def save(path, data):\n    with open(path, 'w') as f:\n        f.write(data)\n")
(def- SAVE-NEW "def save(path, data):\n    tmp = path + '.tmp'\n    with open(tmp, 'w') as f:\n        f.write(data)\n    os.replace(tmp, path)\n")
(defn- sub [old new s] (string/replace old new s))
(defn- hl [path & ops] {:input (string "*** Begin Patch\n[" path "#{TAG}]\n" (string/join ops "\n") "\n*** End Patch\n")})

(def edit-cases
  [# --- replace mode
   ["replace" "single-line" "m.py" PY {:old_string "        data = f.read()" :new_string "        data = f.read().strip()"}
    (sub "f.read()" "f.read().strip()" PY)]
   ["replace" "multi-line-block" "m.py" PY {:old_string SAVE-OLD :new_string SAVE-NEW} (sub SAVE-OLD SAVE-NEW PY)]
   ["replace" "replace-all" "r.py" REPEAT {:old_string "alpha" :new_string "first" :replace_all true}
    (string/replace-all "alpha" "first" REPEAT)]
   ["replace" "ambiguous-refused" "r.py" REPEAT {:old_string "alpha" :new_string "first"} :same]
   ["replace" "not-found-refused" "r.py" REPEAT {:old_string "delta = 4" :new_string "delta = 5"} :same]
   ["replace" "delete-lines" "m.py" PY {:old_string "import os\n\n\n" :new_string ""} (string/slice PY 12)]
   ["replace" "crlf-file" "c.txt" CRLF {:old_string "second line" :new_string "2nd line"} (sub "second line" "2nd line" CRLF)]
   ["replace" "crlf-multiline" "c.txt" CRLF {:old_string "first line\nsecond line" :new_string "line A\nline B"}
    "line A\r\nline B\r\nthird line\r\n"]
   ["replace" "utf8" "u.txt" UTF {:old_string "emoji = \"🙂\"" :new_string "emoji = \"🎉\""} (sub "🙂" "🎉" UTF)]
   ["replace" "no-final-newline" "n.txt" NOEOL {:old_string "three" :new_string "three\nfour"} "one\ntwo\nthree\nfour"]
   ["replace" "dollar-patterns" "r.py" REPEAT {:old_string "beta = alpha + 1" :new_string "beta = '$&$1$$'"}
    (sub "beta = alpha + 1" "beta = '$&$1$$'" REPEAT)]
   ["replace" "tabs" "t.go" TABS {:old_string "\t\treturn 1" :new_string "\t\treturn 2"} (sub "return 1" "return 2" TABS)]
   ["replace" "indent-mismatch-fuzzy" "m.py" PY {:old_string "    with open(path) as f:\n      data = f.read()"
                                                 :new_string "    with open(path) as f:\n        data = f.read(4096)"}
    (sub "f.read()" "f.read(4096)" PY)]
   ["replace" "markdown-bullet" "d.md" MD {:old_string "- item two\n" :new_string "- item two\n- item three\n"}
    (sub "- item two\n" "- item two\n- item three\n" MD)]
   # --- hashline mode (line numbers of the fixture as read)
   ["hashline" "range-1" "m.py" PY (hl "m.py" "PUT 6.=6:" "+        data = f.read().strip()") (sub "f.read()" "f.read().strip()" PY)]
   ["hashline" "range-grow" "m.py" PY (hl "m.py" "PUT 10.=12:" "+def save(path, data):" "+    tmp = path + '.tmp'"
                                          "+    with open(tmp, 'w') as f:" "+        f.write(data)" "+    os.replace(tmp, path)")
    (sub SAVE-OLD SAVE-NEW PY)]
   ["hashline" "insert-before" "r.py" REPEAT (hl "r.py" "PUT <1:" "+# constants") (string "# constants\n" REPEAT)]
   ["hashline" "insert-after" "r.py" REPEAT (hl "r.py" "PUT >2:" "+delta = beta")
    "alpha = 1\nbeta = alpha + 1\ndelta = beta\ngamma = alpha * 2\n"]
   ["hashline" "append-eof" "r.py" REPEAT (hl "r.py" "PUT >$:" "+omega = 0") (string REPEAT "omega = 0\n")]
   ["hashline" "cut-range" "m.py" PY (hl "m.py" "CUT 1.=3") (string/slice PY 12)]
   ["hashline" "two-ops" "r.py" REPEAT (hl "r.py" "PUT 1.=1:" "+alpha = 10" "PUT 3.=3:" "+gamma = alpha * 3")
    "alpha = 10\nbeta = alpha + 1\ngamma = alpha * 3\n"]
   ["hashline" "blank-and-literal-plus" "d.md" MD (hl "d.md" "PUT >4:" "+- item three" "+" "++ plus line")
    "# Title\n\n- item one\n- item two\n- item three\n\n+ plus line\n\n## Section\n\nBody text.\n"]
   ["hashline" "stale-tag-refused" "r.py" REPEAT {:input "*** Begin Patch\n[r.py#0000]\nPUT 1.=1:\n+alpha = 10\n*** End Patch\n"} :same]
   ["hashline" "crlf-file" "c.txt" CRLF (hl "c.txt" "PUT 2.=2:" "+2nd line") (sub "second line" "2nd line" CRLF)]
   ["hashline" "no-final-newline" "n.txt" NOEOL (hl "n.txt" "PUT >$:" "+four") "one\ntwo\nthree\nfour"]
   ["hashline" "utf8" "u.txt" UTF (hl "u.txt" "PUT 2.=2:" "+emoji = \"🎉\"") (sub "🙂" "🎉" UTF)]
   ["hashline" "block-op" "m.py" PY (hl "m.py" "PUT 10*:" "+def save(path, data):" "+    open(path, 'w').write(data)")
    (sub SAVE-OLD "def save(path, data):\n    open(path, 'w').write(data)\n" PY)]
   ["hashline" "register-move" "r.py" REPEAT (hl "r.py" "CUT 3.=3 @g" "PUT <1 @g") "gamma = alpha * 2\nalpha = 1\nbeta = alpha + 1\n"]])

(defn edit-task-name [mode name] (string "e-" mode "-" name))

(each [mode name path before args after] edit-cases
  (def expected (if (= after :same) before after))
  (put omp-tasks (edit-task-name mode name)
       {:mode mode :files {path before} :edit-path path :answer "Edited." :expected expected :refusal (= after :same)
        :steps [(step "read" {:path path}) (step "edit" (if (= mode "replace") (merge {:path path} args) args))]
        :check |(= (content $ path) expected)}))

# ------------------------------------------------------------ Rust suite (prime-agent vs port)
# Each step is an `eval` cell written once per dialect -- Scheme for the Rust agent's Chez
# kernel, Janet for the port -- doing the same work with the same fs-* family. Tags are
# `[bench:rust-TASK:RUN]`.

(defn- lit "A string literal valid in both Janet and Scheme." [s]
  (string "\"" (string/replace-all "\"" "\\\"" (string/replace-all "\\" "\\\\" s)) "\""))

(def- s-prelude "(define (len x) (if (vector? x) (vector-length x) (length x))) (define (field r k) (cdr (assq k r))) ")

(defn- cell [scheme janet expect] {:tool "eval" :dialects {:scheme scheme :janet janet} :expect expect})
(defn- expecting [c expect] (merge c {:expect expect}))

(defn- bash-snippet [cmd expect]
  (cell (string "(let ([r (bash " (lit cmd) ")]) (string-append \"exit=\" (number->string (cdr (assq 'exit-code r))) \"\\n\" (cdr (assq 'output r))))")
        (string "(let [r (bash " (lit cmd) ")] (string \"exit=\" (r :exit) \"\\n\" (r :output)))")
        expect))

(defn- read-snippet [path expect]
  (cell (string "(cdr (assq 'text (fs-read " (lit path) ")))") (string "(fs-read " (lit path) ")") expect))

(defn- edit-snippet [path old new]
  (cell (string "(begin (fs-edit " (lit path) " (list (cons 'old " (lit old) ") (cons 'new " (lit new) "))) \"edited ok\")")
        (string "(do (fs-edit " (lit path) " " (lit old) " " (lit new) ") \"edited ok\")")
        "edited ok"))

(defn- grep-count-snippet [pattern path glob lbl]
  (cell (string s-prelude "(string-append \"" lbl "=\" (number->string (len (field (fs-grep " (lit pattern)
                " path: " (lit path) " glob: " (lit glob) ") 'matches))))")
        (string "(string \"" lbl "=\" (length (fs-grep " (lit pattern) " :path " (lit path) " :glob " (lit glob) ")))")
        nil))

(defn- grep-lines-snippet [pattern path expect]
  (cell (string "(cdr (assq 'text (fs-grep " (lit pattern) " path: " (lit path) ")))")
        (string "(string/join (fs-grep " (lit pattern) " :path " (lit path) ") \"\\n\")")
        expect))

(defn- find-count-snippet [path glob lbl]
  (cell (string s-prelude "(string-append \"" lbl "=\" (number->string (len (field (fs-find path: " (lit path)
                " glob: " (lit glob) ") 'entries))))")
        (string "(string \"" lbl "=\" (length (fs-find :path " (lit path) " :glob " (lit glob) ")))")
        nil))

(defn- write-snippet [path text]
  (cell (string "(begin (fs-write " (lit path) " " (lit text) ") \"written ok\")")
        (string "(do (fs-write " (lit path) " " (lit text) ") \"written ok\")")
        "written ok"))

(def rust-base-files
  {"README.md" (string "# Widget\n\nWidget is a tiny fixture project for the agent benchmark.\n"
                       "Version: 1.4.2\n\n## Layout\n\n- src/: the code\n- data/: inputs\n- check.sh: the acceptance check\n"
                       ;(seq [i :range [0 20]] (string "\nNote " i ": the quick brown fox jumps over the lazy dog.\n")))
   "src/config.txt" "# widget settings\nname = widget\nmax_retries = 3\ntimeout_ms = 250\n"
   "src/a.py" (string "def parse(text):\n    # TODO: handle empty input\n    return text.split()\n\n"
                      "def total(xs):\n    # TODO: overflow guard\n    return sum(xs)\n"
                      ;(seq [i :range [0 15]] (string "\ndef helper_" i "(x):\n    return x + " i "\n")))
   "src/b.py" "def render(x):\n    # TODO: escape html\n    return str(x)\n"
   "src/c.py" "def main():\n    # TODO: argument parsing\n    print('widget')\n"
   "data/numbers.txt" (string ;(seq [i :range [1 101]] (string i "\n")))
   "check.sh" "#!/bin/sh\nif grep -q '^max_retries = 5$' src/config.txt; then echo CHECK OK; else echo CHECK FAIL; exit 1; fi\n"})

(defn- check-unchanged [ws] (truthy? (string/find "max_retries = 3" (or (content ws "src/config.txt") ""))))
(defn- check-edit [ws]
  (def c (or (content ws "src/config.txt") ""))
  (and (string/find "max_retries = 5" c) (not (string/find "max_retries = 3" c))))
(defn- check-multi [ws]
  (def a (or (content ws "src/a.py") ""))
  (and (check-edit ws) (string/find "# handled: empty input" a) (not (string/find "TODO: handle empty input" a))
       (string/find "Resolved 1 TODO" (or (content ws "NOTES.md") ""))))

# Every source file still defines its functions (formerly a python3 ast.parse check).
(def- defs-check "for f in src/a.py src/b.py src/c.py; do grep -q '^def ' \"$f\" || exit 1; done; echo PARSE OK")

(def rust-tasks
  @{"rust-hello" {:steps [] :answer "Hello from the bench." :check check-unchanged}
    "rust-read" {:steps [(read-snippet "README.md" "Version: 1.4.2")
                         (cell "(cdr (assq 'total-lines (fs-read \"data/numbers.txt\")))"
                               "(length (filter |(not (empty? $)) (string/split \"\\n\" (fs-read \"data/numbers.txt\"))))"
                               "100")]
                 :answer "Widget 1.4.2; data/numbers.txt has 100 lines." :check check-unchanged}
    "rust-grep" {:steps [(expecting (grep-count-snippet "TODO" "src" "*.py" "TODOS") "TODOS=4")
                         (expecting (find-count-snippet "src" "*.py" "PYFILES") "PYFILES=3")
                         (grep-lines-snippet "def " "src" "helper_14")]
                 :answer "4 TODOs across 3 Python files." :check check-unchanged}
    "rust-bash" {:steps [(bash-snippet "echo FILES=$(ls src | wc -l)" "FILES=4")
                         (bash-snippet "seq 1 2000 | awk '{s+=$1} END {print \"SUM=\" s}'" "SUM=2001000")
                         (bash-snippet "sh check.sh" "CHECK FAIL")]
                 :answer "4 files; the sum is 2001000; the check fails before the fix." :check check-unchanged}
    "rust-edit" {:steps [(read-snippet "src/config.txt" "max_retries = 3")
                         (edit-snippet "src/config.txt" "max_retries = 3" "max_retries = 5")
                         (bash-snippet "sh check.sh" "CHECK OK")]
                 :answer "max_retries is now 5 and the check passes." :check check-edit}
    "rust-multi" {:steps [(grep-lines-snippet "TODO" "src" "a.py")
                          (read-snippet "src/a.py" "def parse")
                          (edit-snippet "src/a.py" "# TODO: handle empty input" "# handled: empty input")
                          (write-snippet "NOTES.md" "Resolved 1 TODO in src/a.py\n")
                          (bash-snippet defs-check "PARSE OK")
                          (expecting (grep-count-snippet "TODO" "src" "*.py" "TODOS") "TODOS=3")
                          (edit-snippet "src/config.txt" "max_retries = 3" "max_retries = 5")
                          (bash-snippet "sh check.sh" "CHECK OK")]
                  :answer "Resolved one TODO, recorded it in NOTES.md, raised max_retries; checks pass."
                  :check check-multi}})
(eachp [k t] rust-tasks (put rust-tasks k (merge t {:step-by-results true})))
(def rust-task-order ["hello" "read" "grep" "bash" "edit" "multi"])

# Every task the server knows, by tag name.
(def all (merge omp-tasks rust-tasks))
