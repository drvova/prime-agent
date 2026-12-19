# OMP's coding tools (agent/coding-tools.janet): pure parts in the host, the tools themselves
# in a sandboxed session under the native policy, and as model tools.

# Hashline snapshot tags: XXH32 (seed 0) of the text without trailing blanks, low 16 bits.
(assert (= "5BF9" (native/hashline-tag "hello\n")))
(assert (= "5D05" (native/hashline-tag "")))
(assert (= "80BA" (native/hashline-tag "a \n b\t\r\nc")))
(assert (= (native/hashline-tag "x\r\ny\r\n") (native/hashline-tag "x\ny\n")) "CRLF and LF share a tag")
(assert (= 1 (native/similarity "same" "same")))
(assert (= 0 (native/similarity "" "x")))
(assert (< 0.57 (native/similarity "kitten" "sitting") 0.58))
(assert (= 0.5 (native/similarity "éa" "éb")) "code points, not bytes")

# Selectors.
(defn sel [s] (parse-selector s))
(assert (deep= @[{:start 50 :end 50}] ((sel "50") :ranges)))
(assert (deep= @[{:start 50 :end nil}] ((sel "50-") :ranges)))
(assert (deep= @[{:start 50 :end 200}] ((sel "50-200") :ranges)))
(assert (deep= @[{:start 50 :end 199}] ((sel "50+150") :ranges)))
(assert (deep= @[{:start 5 :end 16} {:start 960 :end 973}] ((sel "5-16,960-973") :ranges)))
(assert (deep= @[{:start 1 :end 12}] ((sel "1-5,4-12") :ranges)) "overlapping ranges merge")
(assert (= :tail ((sel "-60") :kind)))
(assert (= 60 ((sel "-60") :count)))
(assert (= :raw ((sel "raw") :kind)))
(assert (let [s (sel "2-4:raw")] (and (= :lines (s :kind)) (s :raw))))
(assert (let [s (sel "raw:-9")] (and (= :tail (s :kind)) (s :raw))))
(assert (= :none ((sel "conflictsx") :kind)))
(defn sel-error [s] (try (do (sel s) nil) ([err] err)))
(assert (= "Line selector 0 is invalid; lines are 1-indexed. Use :1." (sel-error "0")))
(assert (= "Invalid range 9-3: end must be >= start." (sel-error "9-3")))
(assert (= "Invalid range 4+0: count must be >= 1." (sel-error "4+0")))
(assert (string/has-prefix? "Invalid selector ':1-2:3'" (sel-error "1-2:3")))
(assert (deep= ["a.txt" "50-60"] (split-read-path "a.txt:50-60")))
(assert (deep= ["a.txt" "1-5:raw"] (split-read-path "a.txt:1-5:raw")))
(assert (deep= ["a.txt" "raw:-9"] (split-read-path "a.txt:raw:-9")))
(assert (deep= ["a:b.txt" nil] (split-read-path "a:b.txt")) "a colon in a name is not a selector")

(assert (= "512B" (format-bytes 512)))
(assert (= "1.5KB" (format-bytes 1536)))
(assert (= "1.0MB" (format-bytes (- (* 1024 1024) 1))) "never 1024.0KB")
(assert (= "just now" (format-age 1)))
(assert (= "3h ago" (format-age (* 3 3600))))

# Replace-mode matching.
(assert (= "  baz()\n  qux()\n" (replace-text "  foo()\n  bar()\n" "foo()\nbar()" "baz()\nqux()" false "a.txt"))
        "a fuzzy match at another depth is re-indented")
(assert (= "x = “a”\ny = 2\n" (replace-text "x = “a”\ny = 1\n" "x = “a”\ny = 1" "x = “a”\ny = 2" false "a.txt")))
(assert (= "b b b" (replace-text "a a a" "a" "b" true "a.txt")))
(defn replace-error [& args] (try (do (replace-text ;args) nil) ([err] err)))
(def dup (replace-error "one\ntwo\none\n" "one" "1" false "f.txt"))
(assert (string/has-prefix? "Found 2 occurrences in f.txt:\n\n  1 | one\n" dup) dup)
(assert (string/has-suffix? "\n\nAdd more context lines to disambiguate." dup))
(def miss (replace-error "alpha\nbeta\n" "alpha\ngamma" "x" false "f.txt"))
(assert (string/has-prefix? "Could not find a close enough match in f.txt.\n\nClosest match (" miss) miss)
(assert (string/find "% similar) at line 1:\n  - gamma\n  + beta\n" miss) miss)
(assert (string/has-suffix? "Closest match was below the 95% similarity threshold." miss))
(assert (= "Could not find a close enough match in f.txt." (replace-error "a\n" "zzz\nyyy\nxxx" "q" false "f.txt")))
(assert (= "old_string must not be empty." (replace-error "a" "" "b" false "f.txt")))
(assert (= "\tbar()\n\t\tbaz()" (adjust-indentation "\tfoo()" "\tfoo()" "\tbar()\n\t\tbaz()")))
(assert (= "    bar()\n        baz()" (adjust-indentation "\tfoo()" "    foo()" "\tbar()\n\t\tbaz()")))
(assert (= "a b \"x-y\"" (normalize-for-fuzzy "  a \t b „x—y‟  ")))

# Hashline input and application.
(def parsed (parse-hashline "*** Begin Patch\n[a.txt#ab12]\nPUT 2.=3:\n+two\nPUT <1:\n+head\nPUT >$:\n+tail\nCUT 5.=5\n*** End Patch"))
(def section (get-in parsed [:sections 0]))
(assert (and (= "a.txt" (section :path)) (= "AB12" (section :tag)) (= 4 (length (section :ops)))))
(def warnings @[])
(assert (deep= @["head" "1" "two" "4" "6" "tail"]
               (apply-hashline ["1" "2" "3" "4" "5" "6"] (section :ops) warnings)))
(assert (deep= @["x"] (apply-hashline [] ((get-in (parse-hashline "[e#0000]\nPUT >$:\n+x") [:sections 0]) :ops) @[])))
(defn hashline-error [input &opt lines env]
  (try (do (apply-hashline (or lines ["a" "b"]) ((get-in (parse-hashline input) [:sections 0]) :ops) @[] env) nil)
    ([err] err)))
(assert (string/has-prefix? "line 1: `REM` and `MV`" (hashline-error "[a#0000]\nREM")))
(assert (string/has-prefix? "line 2: `-` rows are not valid" (hashline-error "[a#0000]\nPUT 1.=1:\n-a\n+b")))
(assert (= "line 1: Invalid absolute range: start 5, end 3. The value after `.=` is an absolute source line, not a line count or replacement length. For one line use `PUT 5:`. For 3 lines starting at 5, use `PUT 5.=7:`."
           (hashline-error "[a#0000]\nPUT 5.=3:\n+x")) "parity: invalid_absolute_range_message")
(assert (string/has-suffix? "For one line use `CUT 2 @r`. For 1 lines starting at 2, use `CUT 2.=2 @r`." (hashline-error "[a#0000]\nCUT 2.=1 @r")))
(assert (= "Line 9 does not exist (file has 2 lines)" (hashline-error "[a#0000]\nPUT 9.=9:\n+x")))
(assert (string/has-prefix? "line 3: anchor line 2 is already targeted" (hashline-error "[a#0000]\nPUT 1.=2:\n+x\nCUT 2.=2")))
(assert (string/has-prefix? "line 1: `PUT <N:` / `PUT >N:` promises body rows" (hashline-error "[a#0000]\nPUT >1:")))
# Locator forms (tokenizer.rs): N-M, N..M and a single N are ranges too; <N* drops the star.
(defn ops-of [input] ((get-in (parse-hashline input) [:sections 0]) :ops))
(assert (deep= @[[:put :range 2 3] [:put :range 4 4] [:put :block 5 nil] [:put :after-block 6 nil] [:put :before 7 nil]
                [:cut :block 8 nil] [:paste :after nil :eof] [:paste :range 9 9]]
               (map |[($ :op) ($ :at) ($ :start) ($ :end)]
                    (ops-of "[a#0000]\nPUT 2-3:\n+x\nPUT 4:\n+x\nPUT 5*:\n+x\nPUT >6*:\n+x\nPUT <7*:\n+x\nCUT 8* @r\nPUT >$\nPUT 9 @r"))))
(assert (string/has-prefix? "line 3: Invalid absolute range" (hashline-error "*** Begin Patch\n[a#0000]\nPUT 1.=1:\n+x\n[b#0000]\nPUT >1:\n+y\n[a#0000]\nPUT 2.=1:\n+z"))
        "rows count each section's body; a merged section counts on")
(assert (string/has-prefix? "input must begin with \"[PATH#HASH]\"" (hashline-error "PUT 1.=1:\n+x")))
(assert (deep= @["a" "" "  " "b"] ((first (ops-of "[a#0000]\nPUT 1.=1:\n+a\n\n  \n+b\n\n")) :body)) "blanks between body rows are kept")
# Register syntax errors (parser.rs).
(assert (string/has-prefix? "line 1: `PUT … @name` pastes the register and never takes `:`" (hashline-error "[a#0000]\nPUT >1 @r:")))
(assert (string/has-prefix? "line 2: A register `PUT` pastes captured lines and takes no `+` body rows." (hashline-error "[a#0000]\nPUT >1 @r\n+x")))
(assert (string/has-prefix? "line 2: `PUT` without `:` is clipboard-backed and takes no body rows." (hashline-error "[a#0000]\nPUT >1\n+x")))
(assert (string/has-prefix? "line 2: `CUT` deletes (and captures)" (hashline-error "[a#0000]\nCUT 1.=1\n+x")))
(assert (string/has-prefix? "line 1: Colonless `PUT` is clipboard-backed, and span targets need a named register" (hashline-error "[a#0000]\nPUT 1.=2")))
(let [w @[]]
  (assert (deep= @["b"] (apply-hashline ["a" "b"] (ops-of "[a#0000]\nPUT 1.=1:") w)))
  (assert (deep= @["Interpreted an empty `PUT` body as deletion. Use `CUT N.=M` or `CUT N*` for bodyless deletes."]
                 ((parse-hashline "[a#0000]\nPUT 1.=1:") :warnings))))
# Registers (clipboard.rs): an anonymous CUT moves to a colonless PUT; named registers
# outlive the call through the clipboard they are kept in.
(assert (deep= @["b" "c" "a"] (apply-hashline ["a" "b" "c"] (ops-of "[a#0000]\nCUT 1.=1\nPUT >3") @[])))
(assert (deep= @["gamma" "alpha" "beta"] (apply-hashline ["alpha" "beta" "gamma"] (ops-of "[r#0000]\nCUT 3.=3 @g\nPUT <1 @g") @[])))
(def clip (new-clipboard))
(assert (deep= @["b"] (apply-hashline ["a" "b"] (ops-of "[a#0000]\nCUT 1.=1 @keep") @[] {:clipboard clip})))
(assert (deep= @["x" "a" "y"] (apply-hashline ["x" "y"] (ops-of "[b#0000]\nPUT >1 @keep") @[] {:clipboard clip})))
(assert (deep= @["a" "z"] (apply-hashline ["y" "z"] (ops-of "[b#0000]\nPUT 1 @keep") @[] {:clipboard clip})) "a named paste over a span")
(let [w @[]]
  (assert (deep= @["x" "y"] (apply-hashline ["x" "y"] (ops-of "[b#0000]\nPUT >1 @nope") w {:clipboard clip})))
  (assert (deep= @["line 1: `@nope` was empty — no `CUT … @nope` precedes this op in this call and no persisted register has that name — so nothing was pasted. Available registers: `@keep`."] w)))
(assert (string/has-prefix? "line 1: `@nope` is empty — no `CUT … @nope` precedes this op in this call" (hashline-error "[a#0000]\nPUT 1.=1 @nope")))
(assert (string/has-prefix? "line 1: Nothing to paste: no unlabeled `CUT` precedes this `PUT` in this call" (hashline-error "[a#0000]\nPUT >1")))
(assert (= "line 3: 2 unlabeled `CUT`s are pending (CUT 1, CUT 2) — an unlabeled paste cannot tell which one you meant. Label the moves (`CUT … @name` → `PUT … @name`), or keep at most one unlabeled `CUT` before each unlabeled paste."
           (hashline-error "[a#0000]\nCUT 1.=1\nCUT 2.=2\nPUT >$" ["a" "b" "c"])))
(assert (= "line 1: `CUT 3.=4 @r` is out of range (file has 2 lines)." (hashline-error "[a#0000]\nCUT 3.=4 @r")))
# Block locators without a grammar (block.rs messages).
(assert (= "line 1: `PUT 1*:` could not resolve a syntactic block beginning on line 1 (block locators need a tree-sitter grammar, and this file type has none). Use `PUT 1.=M:` with explicit lines.\n\n*1:a\n 2:b"
           (hashline-error "[a#0000]\nPUT 1*:\n+x")))
(assert (string/has-prefix? "line 1: `CUT 2* @r` could not resolve" (hashline-error "[a#0000]\nCUT 2* @r")))
(let [w @[]]
  (assert (deep= @["a" "x" "b"] (apply-hashline ["a" "b"] (ops-of "[a#0000]\nPUT >1*:\n+x") w)))
  (assert (deep= @["`PUT >1*:` could not resolve a syntactic block on line 1, so it was applied as plain `PUT >1:`. Verify the landing line; anchor on a line that OPENS a construct."] w)))
(let [w @[]]
  (apply-hashline ["f() {" "}"] (ops-of "[a#0000]\nPUT >2*:\n+x") w)
  (assert (deep= @["`PUT >2*:` anchors on a closing delimiter, so it was applied as plain `PUT >2:`. Anchor on the line that OPENS the construct."] w)))

# The post-edit preview (diff_string.rs): jsdiff runs, 2 context lines, no elision between
# distant hunks, enclosing brackets past the window, long added runs collapsed.
(assert (deep= @[{:count 1 :added false :removed false} {:count 1 :added false :removed true} {:count 2 :added true :removed false}]
               (diff-runs ["a\n" "b"] ["a\n" "b\n" "c"])))
(assert (= "1:a\n2:b\n3:X\n4:d\n5:e\n9:i\n10:j\n11:Y\n12:l"
           (edit-preview "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl\n" "a\nb\nX\nd\ne\nf\ng\nh\ni\nj\nY\nl\n")))
(assert (= "1:new" (edit-preview "" "new\n")))
(assert (= "1:one\n2:two\n3:three\n4:four" (edit-preview "one\ntwo\nthree" "one\ntwo\nthree\nfour" "n.txt"))
        "bench no-final-newline: the unterminated last line is changed too")
(def body (string/join (map |(string "  v" $ ";") (range 1 9)) "\n"))
(assert (= "1:function renamed() {\n2:  v1;\n3:  v2;\n…\n10:}"
           (edit-preview (string "function outer() {\n" body "\n}\n") (string "function renamed() {\n" body "\n}\n")))
        "lexical scan: the closing brace of the changed opener")
(def added (string/join (map |(string "n" $) (range 1 46)) "\n"))
(assert (= (string/join [;(map |(string $ ":n" $) (range 1 21)) "…" ;(map |(string $ ":n" $) (range 26 46))] "\n")
           (edit-preview "" (string added "\n"))) "45 added rows keep 20 on each side")
(def rewrite (edit-preview (string/join (map |(string "old " $) (range 800)) "\n")
                               (string/join (map |(string "new " $) (range 800)) "\n")))
(assert (and (string/has-prefix? "1:new 0\n" rewrite) (string/find "\n20:new 19\n…\n781:new 780\n" rewrite)
             (string/has-suffix? "\n800:new 799" rewrite))
        "a rewrite past the diff budget: one removed and one added run")

# Path entries and grouped listings.
(def entries (path-entries "src/**/*.ts;*.md;!**/*.test.ts;lib"))
(assert (deep= @[{:base "src" :globs @["**/*.ts"]} {:base "." :globs @["**/*.md"]} {:base "lib" :globs []}]
               (entries :targets)))
(assert (deep= @["**/*.test.ts"] (entries :excludes)))
(assert (deep= @["a.ts" "b.ts" "c{x}.ts"] @[;(expand-braces "{a,b}.ts") ;(expand-braces "c{x}.ts")]))
(assert (= "top.md\n# src/a/\nx.ts\n## b/\ny.ts\n# lib/\nz.ts"
           (glob-grouped-paths ["top.md" "src/a/x.ts" "src/a/b/y.ts" "lib/z.ts"])))

# Middle elision of long command output.
(def [cut notice] (truncate-middle (string/join (map string (range 5000)) "\n")))
(assert (string/find "\n[…2000ln elided…]\n" cut))
(assert (= "Showing lines 1-1500 and 3501-5000 of 5000; 2000 middle lines (9.8KB) elided" notice) notice)
(assert (deep= ["short" nil] (truncate-middle "short")))

# The tools in a sandboxed session, under the native policy.
(def root (string (or (os/getenv "TMPDIR") "/tmp") "/omp-tools-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
(defn remove-tree [p]
  (when (= :directory (os/lstat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/lstat p) (os/rm p)))
(defn session [access] (open-eval-session :timeout 20 :limits {:root root :access access}))
(defn value [s code]
  (def reply (eval-in-session s code))
  (assert (reply :ok) (string code " => " (reply :error)))
  (reply :value))
(defn failure [s code]
  (def reply (eval-in-session s code))
  (assert (not (reply :ok)) (string code " should fail: " (reply :value)))
  (reply :error))
(defn file [name] (string (slurp (string root "/" name))))

(defer (remove-tree root)
  (os/mkdir root)
  (os/mkdir (string root "/src"))
  (os/mkdir (string root "/src/deep"))
  (spit (string root "/ten.txt") (string/join (map |(string "line " $) (range 1 11)) "\n" ))
  (spit (string root "/big.txt") (string (string/join (map |(string "row " $) (range 1 401)) "\n") "\n"))
  (spit (string root "/wide.txt") (string (string/repeat "w" 800) "\nshort\n"))
  (spit (string root "/src/a.janet") "(def a 1)\n(def b 2)\n")
  (spit (string root "/src/deep/c.janet") "(def c 3)\n")
  (spit (string root "/.gitignore") "ignored.txt\n")
  (spit (string root "/ignored.txt") "def hidden here\n")
  (spit (string root "/crlf.txt") "one\r\ntwo\r\n")

  (def reader (session :read))
  # read: default window, selectors with their padding, notices.
  (assert (= (string (string/join (map |(string "row " $) (range 1 301)) "\n")
                     "\n\n[100 more lines in file. Use big.txt:301- to continue]")
             (value reader `(tool/read "big.txt")`)))
  (assert (= "line 4\nline 5\nline 6\nline 7\nline 8\n\n[2 more lines in file. Use ten.txt:9- to continue]"
             (value reader `(tool/read "ten.txt:5")`)) "1 before, 3 after")
  (assert (= "line 8\nline 9\nline 10" (value reader `(tool/read "ten.txt:-2")`)) "a tail is a range, padded too")
  (assert (= "line 2\nline 3\n" (value reader `(tool/read "ten.txt:2-3:raw")`)) "raw is exact")
  (assert (= "line 1\nline 2\n…\nline 9" (value reader `(tool/read "ten.txt:1-2,9")`)))
  (assert (= "line 5\nline 6\nline 7\nline 8\nline 9\nline 10" (value reader `(tool/read "ten.txt:6-")`)))
  (assert (string/has-suffix? "\n\n[392 more lines in file. Use big.txt:9- to continue]" (value reader `(tool/read "big.txt:2-5")`)))
  (assert (= "Line 50 is beyond end of file (10 lines total). Use ten.txt:1- to read from the start, or ten.txt:10 to read the last line."
             (value reader `(tool/read "ten.txt:50")`)))
  (assert (= "line 1\n[Range 40-41 is beyond end of file (10 lines total); skipped]" (value reader `(tool/read "ten.txt:1,40-41")`)))
  (def wide (value reader `(tool/read "wide.txt")`))
  (assert (string/has-prefix? (string (string/repeat "w" 768) "…\nshort") wide))
  (assert (string/has-suffix? "[Some lines truncated to 768 chars. Use wide.txt:raw:1-1 to read line 1 whole]" wide))
  (assert (= "one\ntwo" (value reader `(tool/read "crlf.txt")`)) "display drops CRs")
  (assert (= "1|(def a 1)\n2|(def b 2)" (value reader `(with-dyns [:omp-line-numbers true] (tool/read "src/a.janet"))`)))
  (def tag (native/hashline-tag (file "src/a.janet")))
  (assert (= (string "[src/a.janet#" tag "]\n1:(def a 1)\n2:(def b 2)")
             (value reader `(with-dyns [:omp-edit-mode :hashline] (tool/read "src/a.janet"))`)))
  (assert (string/find "Invalid range 3-2" (failure reader `(tool/read "ten.txt:3-2")`)))
  (assert (string/find "no such file" (failure reader `(tool/read "nope.txt")`)))
  (assert (string/find "outside the session root" (failure reader `(tool/read "../etc/passwd")`)))
  (def listing (value reader `(tool/read "src")`))
  (assert (string/has-prefix? ".\n  - " listing) listing)
  (assert (string/find "  - deep/ just now\n    - c.janet 10B just now" listing) listing)
  (assert (string/find "  - a.janet 20B just now" listing) listing)
  (os/mkdir (string root "/empty"))
  (assert (= "(empty directory)" (value reader `(tool/read "empty")`)))
  (assert (string/find "missing field path" (failure reader `(tool/read)`)))
  (assert (string/find "unknown or null field" (failure reader `(tool/read "x" :offset 3)`)))

  # grep: grouped rows, gitignore, case, single-file form, paging.
  (def found (value reader `(tool/grep "def [ab]")`))
  (assert (= "# src/\n## a.janet\n*1|(def a 1)\n*2|(def b 2)" found) found)
  (assert (= "*1|(def a 1)" (value reader `(tool/grep "def a" :path "src/a.janet")`)))
  (assert (= "No matches found" (value reader `(tool/grep "zzqq")`)))
  (assert (= "No matches found\nGitignored files match (e.g. ignored.txt); pass `gitignore: false` to search them."
             (value reader `(tool/grep "hidden here")`)))
  (assert (= "# ignored.txt\n*1|def hidden here" (value reader `(tool/grep "hidden here" :gitignore false)`)))
  (assert (= "# src/\n## a.janet\n*1|(def a 1)" (value reader `(tool/grep "DEF A" :case false :path "src/*.janet")`)))
  (assert (= "*2|(def b 2)" (value reader `(tool/grep "def" :path "src/a.janet:2-9")`)))
  (assert (string/find "invalid pattern" (failure reader `(tool/grep "(")`)))
  (assert (= (string "[src/a.janet#" tag "]\n*1:(def a 1)")
             (value reader `(with-dyns [:omp-edit-mode :hashline] (tool/grep "def a" :path "src/a.janet"))`)))
  (os/mkdir (string root "/many"))
  (each i (range 25) (spit (string root "/many/f" (string/format "%02d" i) ".txt") "needle\n"))
  (def page (value reader `(tool/grep "needle" :path "many")`))
  (assert (string/has-suffix? "\n\nShowing files 1-20 of 25. Use skip=20 for the next page, or narrow paths/pattern." page) page)
  (assert (string/find "## f24.txt" (value reader `(tool/grep "needle" :path "many" :skip 20)`)))
  (assert (= "No more results (25 files total; skip=30 is past the end)" (value reader `(tool/grep "needle" :path "many" :skip 30)`)))
  (spit (string root "/many/hot.txt") (string/repeat "needle\n" 12))
  (assert (string/find "More than 10 matches in many/hot.txt; grep keeps the first 10 per file"
                       (value reader `(tool/grep "needle" :path "many" :skip 20)`)))

  # glob: newest first, folded headers, gitignore, hidden, exclusions, limits.
  (os/touch (string root "/src/deep/c.janet") 1000 1000)
  (assert (= "# src/\na.janet\n## deep/\nc.janet" (value reader `(tool/glob :path "src/**/*.janet")`)))
  (assert (= "# src/\na.janet" (value reader `(tool/glob :path "**/*.janet;!**/deep/**")`)))
  (assert (= "No files found matching pattern" (value reader `(tool/glob :path "*.rs")`)))
  (assert (= "No files found matching pattern" (value reader `(tool/glob :path "ignored.*")`)))
  (assert (= "ignored.txt" (value reader `(tool/glob :path "ignored.*" :gitignore false)`)))
  (assert (= ".gitignore" (value reader `(tool/glob :path ".git*")`)))
  (assert (= "No files found matching pattern" (value reader `(tool/glob :path ".git*" :hidden false)`)))
  (assert (= "# src/\na.janet" (value reader `(tool/glob :path "src/*.{janet,rs}")`)) "dir/*.x is not recursive")
  (def limited (value reader `(tool/glob :path "many/*" :limit 5)`))
  (assert (string/has-suffix? "\n\n[5 results limit reached. Use limit=10 for more]" limited) limited)
  (assert (string/has-suffix? "\n\n[200 results limit reached (limit=500 clamped to the max of 200)]"
                              (do (each i (range 200) (spit (string root "/many/g" i) "x"))
                                (value reader `(tool/glob :path "many" :limit 500)`))))
  (assert (= "No files found matching pattern\nSkipped missing paths: nowhere" (value reader `(tool/glob :path "nowhere")`)))
  (assert (string/find "may not write" (failure reader `(tool/write "x.txt" :content "x")`)))
  (assert (string/find "may not run" (failure reader `(tool/bash "true")`)))
  (close-eval-session reader)

  # write and edit.
  (def writer (session :write))
  (assert (= "Successfully wrote 6 bytes to out/new.txt" (value writer `(tool/write "out/new.txt" :content "hello\n")`)))
  (assert (= "hello\n" (file "out/new.txt")))
  (assert (= "Successfully wrote 10 bytes to crlf.txt\nNote: kept the replaced file's CRLF line endings."
             (value writer `(tool/write "crlf.txt" :content "uno\ndos\n")`)))
  (assert (= "uno\r\ndos\r\n" (file "crlf.txt")))
  (assert (= (string "[h.txt#" (native/hashline-tag "x\n") "]\nSuccessfully wrote 2 bytes to h.txt")
             (value writer `(with-dyns [:omp-edit-mode :hashline] (tool/write "h.txt" :content "x\n"))`)))
  (assert (= "[src/a.janet]\n1:(def a 1)\n2:(def b 20)"
             (value writer `(tool/edit "src/a.janet" :old_string "(def b 2)" :new_string "(def b 20)")`)))
  (assert (= "(def a 1)\n(def b 20)\n" (file "src/a.janet")))
  (value writer `(tool/edit "crlf.txt" :old_string "dos" :new_string "tres")`)
  (assert (= "uno\r\ntres\r\n" (file "crlf.txt")) "edits keep CRLF")
  (assert (string/has-prefix? "Found 2 occurrences in src/a.janet" (failure writer `(tool/edit "src/a.janet" :old_string "def" :new_string "x")`)))
  (value writer `(tool/edit "src/a.janet" :old_string "def" :new_string "var" :replace_all true)`)
  (assert (= "(var a 1)\n(var b 20)\n" (file "src/a.janet")))
  (assert (= "Edits to src/a.janet resulted in no changes being made."
             (failure writer `(tool/edit "src/a.janet" :old_string "var a" :new_string "var a")`)))
  (assert (= "File not found: missing.txt" (failure writer `(tool/edit "missing.txt" :old_string "a" :new_string "b")`)))
  (assert (string/find "outside the session root" (failure writer `(tool/write "../escape.txt" :content "x")`)))

  # Hashline edits: the tag from a read, stale tags refused with the current rows.
  (spit (string root "/h.txt") "one\ntwo\nthree\n")
  (defn hl [code] (string "(with-dyns [:omp-edit-mode :hashline] " code ")"))
  (def h-tag (native/hashline-tag "one\ntwo\nthree\n"))
  (value writer (hl `(tool/read "h.txt")`))
  (def edited (value writer (hl (string/format "(tool/edit :input %j)" (string "[h.txt#" h-tag "]\nPUT 2.=2:\n+TWO\nPUT >$:\n+four")))))
  (def new-tag (native/hashline-tag "one\nTWO\nthree\nfour\n"))
  (assert (= (string "[h.txt#" new-tag "]\n1:one\n2:TWO\n3:three\n4:four") edited) edited)
  (assert (= "one\nTWO\nthree\nfour\n" (file "h.txt")))
  (def stale (failure writer (hl (string/format "(tool/edit :input %j)" (string "[h.txt#" h-tag "]\nCUT 1.=1")))))
  (assert (string/has-prefix? "Edit rejected for h.txt: file changed between read and edit.\nThe current file hashes to #" stale) stale)
  (assert (string/find "\n\n*1:one\n 2:TWO\n 3:three" stale) stale)
  (assert (string/has-prefix? "Edit rejected for h.txt: hash #FFFF is not from this session."
                              (failure writer (hl `(tool/edit :input "[h.txt#FFFF]\nCUT 1.=1")`))))
  (assert (string/has-prefix? "Edit rejected for h.txt: the header needs this file's current tag"
                              (failure writer (hl `(tool/edit :input "[h.txt]\nCUT 1.=1")`))))
  (value writer (hl (string/format "(tool/edit :input %j)" (string "[h.txt#" new-tag "]\nCUT 2.=3"))))
  (assert (= "one\nfour\n" (file "h.txt")))
  # A named register outlives the call: CUT … @name here, PUT … @name in a later edit.
  (spit (string root "/m1.txt") "keep\nmove me\n")
  (spit (string root "/m2.txt") "first\n")
  (value writer (hl `(tool/read "m1.txt")`))
  (value writer (hl `(tool/read "m2.txt")`))
  (value writer (hl (string/format "(tool/edit :input %j)" (string "[m1.txt#" (native/hashline-tag "keep\nmove me\n") "]\nCUT 2.=2 @mv"))))
  (assert (= "keep\n" (file "m1.txt")))
  (def pasted (value writer (hl (string/format "(tool/edit :input %j)" (string "[m2.txt#" (native/hashline-tag "first\n") "]\nPUT >$ @mv")))))
  (assert (= "first\nmove me\n" (file "m2.txt")))
  (assert (string/has-suffix? "]\n1:first\n2:move me" pasted) pasted)
  (close-eval-session writer)

  # bash: output, notices, failures.
  (def shell (session :shell))
  (assert (= "hi\n" (value shell `(tool/bash "echo hi")`)))
  (assert (= "(no output, exit code 0)" (value shell `(tool/bash "true")`)))
  (assert (= "oops\n\n\n[exit code 3]" (failure shell `(tool/bash "echo oops; exit 3")`)))
  (assert (= "(no output)\n\n[exit code 1]" (failure shell `(tool/bash "false")`)))
  (assert (peg/match ~(* "(no output, exit code 0)\n\n[took 1." :d :d "s]" -1) (value shell `(tool/bash "sleep 1.05")`)))
  (assert (= "x\n\n\n[timed out after 1s]" (failure shell `(tool/bash "echo x; sleep 5" :timeout 1)`)))
  (def long (value shell `(tool/bash "seq 1 400000")`))
  (assert (string/has-prefix? "1\n2\n" long))
  (assert (string/find "\n400000\n\n\n[Showing lines 1-" long))
  (assert (string/find " of 400000; " long) "lines the native capture elided are counted")
  (assert (< (length long) 60000))
  (assert (= "{:exit 3 :output \"\"}" (value shell `(bash "exit 3")`)) "the eval cell's bash keeps its shape")
  (assert (nil? (string/find "local://" long)) "without a session file nothing is saved or named")
  (assert (= "No session - local:// unavailable" (failure shell `(tool/read "local://0.log")`)))
  (close-eval-session shell)

  # Long bash output is saved as a spill (local://N.log) in the session's local:// root,
  # outside the worker's root, through the host's "spill" operation; read reads it back.
  (def spills (string root ".session/local"))
  (defer (remove-tree (string root ".session"))
    (def spiller (open-eval-session :timeout 20 :limits {:root root :access :shell}
                                    :handlers (spill-handlers spills :shell)))
    (def seq-text (string (string/join (map string (range 1 20001)) "\n") "\n"))
    (def first-run (value spiller `(tool/bash "seq 1 20000")`))
    (assert (string/has-suffix? "\n\n[Showing lines 1-1500 and 18501-20000 of 20000; 17000 middle lines (91.3KB) elided. Read local://0.log for full output]"
                                first-run) first-run)
    (assert (= seq-text (string (slurp (string spills "/0.log")))) "the spill holds the whole output")
    (assert (string/has-suffix? "Read local://1.log for full output]" (value spiller `(tool/bash "seq 1 20000")`)))
    (spit (string spills "/7.log") "planted\n")
    (assert (string/has-suffix? "Read local://8.log for full output]" (value spiller `(tool/bash "seq 1 20000")`))
            "a new id follows the highest one in the root")
    (assert (= "hi\n" (value spiller `(tool/bash "echo hi")`)) "short output is not saved")
    (assert (deep= @["0.log" "1.log" "7.log" "8.log"] (sort (os/dir spills))))
    # What the native capture already cut is saved as captured, and said to be a sample.
    (def cut-run (value spiller `(tool/bash "seq 1 400000")`))
    (assert (peg/match ~(* (thru "elided. Read local://9.log for a head/tail sample of the output; ") (thru "B from its middle was not saved]") -1)
                       cut-run) cut-run)
    (assert (string/find "\n[output truncated: " (slurp (string spills "/9.log"))))
    # read: local://N.log with the usual selectors, read-only, nothing else under local://.
    (assert (= "1\n2\n3\n" (value spiller `(tool/read "local://0.log:raw:1-3")`)))
    (assert (= "1\n2\n3\n4\n5\n6\n\n[19994 more lines in file. Use local://0.log:7- to continue]"
               (value spiller `(tool/read "local://0.log:1-3")`)))
    (assert (= "19998\n19999\n20000" (value spiller `(tool/read "local://1.log:-2")`)))
    (assert (= "planted" (value spiller `(with-dyns [:omp-edit-mode :hashline] (tool/read "local://7.log"))`)))
    (assert (= "Local file not found: local://5.log" (failure spiller `(tool/read "local://5.log")`)))
    (each path ["local://../x" "local://foo" "local://0.log/../../x" "local://0.logx" "LOCAL://../0.log"
                  "local://007.log" "local://1234567890.log"]
      (assert (string/has-prefix? "Only saved outputs can be read through local:// here"
                                  (failure spiller (string/format "(tool/read %j)" path))) path))
    (assert (= "not a spill id: ../0" (failure spiller `(cap/call "spill-read" "../0")`)) "the host checks the id too")
    (assert (= "not a spill id: 07" (failure spiller `(cap/call "spill-read" "07")`)) "one spelling per id")
    # A save holds at most what bash captures, and claims no file for a bad request.
    (def saved (sort (os/dir spills)))
    (assert (= (string "spill-save: over " spill-max-bytes " bytes")
               (failure spiller (string/format "(cap/call \"spill-save\" (string/repeat \"x\" %d))" (+ 1 spill-max-bytes)))))
    (assert (= "spill-save: no text" (failure spiller `(cap/call "spill-save")`)))
    (assert (deep= saved (sort (os/dir spills))) "nothing was claimed")
    # Ids stop at 9 digits; past the last one a save fails, and bash says so (OMP's words).
    (spit (string spills "/999999999.log") "last\n")
    (assert (string/has-suffix? "elided. Full output was not saved completely (artifact open failed)]"
                                (value spiller `(tool/bash "seq 1 20000")`)))
    (assert (= "last" (value spiller `(tool/read "local://999999999.log")`)))
    (os/rm (string spills "/999999999.log"))
    (close-eval-session spiller)
    # Saving is for sessions that run bash; reading for those that may read.
    (def read-spills (open-eval-session :timeout 20 :limits {:root root :access :read}
                                        :handlers (spill-handlers spills :read)))
    (assert (= "unknown capability request" (failure read-spills `(cap/call "spill-save" "x")`)))
    (assert (= "1\n2\n" (value read-spills `(tool/read "local://0.log:raw:1-2")`)))
    (close-eval-session read-spills)
    (assert (deep= @[] (keys (spill-handlers spills :none))))
    # A local:// root (or session directory) that is a symlink is neither written nor read.
    (def elsewhere (string root ".session/elsewhere"))
    (os/mkdir elsewhere)
    (spit (string elsewhere "/0.log") "outside\n")
    (os/mkdir (string root ".session/linked"))
    (os/symlink elsewhere (string root ".session/linked/local"))
    (def linked (spill-handlers (string root ".session/linked/local") :shell))
    (assert (string/has-prefix? "artifact open failed: spill directory" (try ((linked "spill-save") ["x"] 1) ([err] err))))
    (assert (string/has-prefix? "spill directory" (try ((linked "spill-read") ["0"] 1) ([err] err))))
    (assert (deep= @["0.log"] (os/dir elsewhere)) "nothing written through the link")
    # An agent saves beside its session file (<session>/local); an in-memory one saves nothing.
    (defn agent-bash [config]
      (def a (open-agent (merge {:registry (standard-registry) :provider :openai :model "m" :root root :access :shell} config)))
      (defer ((a :close))
        (get-in (run-tool (get-in a [:agent :tools]) {:id "b" :name "bash" :arguments {:command "seq 1 20000"}}) [:content 0 :text])))
    (def ctx (open-session-context nil :dirs (merge (data-dirs :env {"HOME" root} :cwd root)
                                                   {:session-dir-override (string root ".session/sessions")})))
    (def session-path (session-path-of ctx))
    (assert (string/has-suffix? "Read local://0.log for full output]" (agent-bash {:context ctx})))
    (assert (= seq-text (string (slurp (string (string/slice session-path 0 -7) "/local/0.log")))))
    (assert (nil? (string/find "local://" (agent-bash {}))) "a session without a file saves nothing")
    # A read-only agent (a read-only task's subagent inherits :spill-root) may read spills, not save them.
    (defn spill-ops [config]
      (def a (open-agent (merge {:registry (standard-registry) :provider :openai :model "m" :root root} config)))
      (defer ((a :close)) (sort (filter |(string/has-prefix? "spill" $) (keys (get-in a [:session :handlers]))))))
    (assert (deep= @["spill-read"] (spill-ops {:access :read :spill-root spills})))
    (assert (deep= @["spill-read" "spill-save"] (spill-ops {:access :shell :spill-root spills}))))

  # The model tools: one declaration per tool gives schema and validation; each call is a
  # cell of the same session.
  (def tool-session (session :shell))
  (def tools (coding-tools (session-evaluator tool-session)))
  (def ast-names (if (empty? (native/ast-languages)) [] ["ast_edit" "ast_grep"]))
  (assert (deep= (sort @[;ast-names "bash" "edit" "glob" "grep" "read" "write"]) (sort (keys tools))))
  (def specs (tabseq [s :in (tool-specs tools)] (s :name) s))
  (assert (deep= @["path" "old_string" "new_string"] (map string (get-in specs ["edit" :parameters :required]))))
  (assert (= :integer (get-in specs ["bash" :parameters :properties :timeout :type])))
  (defn call [name arguments] (run-tool tools {:id "t" :name name :arguments arguments}))
  (assert (= "line 1\nline 2\n" (get-in (call "read" {:path "ten.txt:1-2:raw"}) [:content 0 :text])))
  (def bad (call "read" {:path 3}))
  (assert (and (bad :error) (= "invalid field path" (get-in bad [:content 0 :text]))))
  (def edit-call (call "edit" {:path "ten.txt" :old_string "line 10" :new_string "line ten"}))
  (assert (not (edit-call :error)) (get-in edit-call [:content 0 :text]))
  (assert (string/has-suffix? "line ten" (file "ten.txt")))
  (def failed (call "bash" {:command "exit 2"}))
  (assert (and (failed :error) (= "(no output)\n\n[exit code 2]" (get-in failed [:content 0 :text]))))
  (def hl-tools (coding-tools (session-evaluator tool-session) :edit-mode :hashline))
  (assert (deep= @["input"] (map string (get-in (first (filter |(= "edit" ($ :name)) (tool-specs hl-tools))) [:parameters :required]))))
  (def hl-read (run-tool hl-tools {:id "r" :name "read" :arguments {:path "h.txt"}}))
  (assert (string/has-prefix? "[h.txt#" (get-in hl-read [:content 0 :text])))
  (close-eval-session tool-session)

  # An untrusted turn may read and search, not write or run.
  (def guarded (session :shell))
  (put guarded :untrusted true)
  (assert (= "line 1\n" (value guarded `(tool/read "ten.txt:1:raw")`)))
  (assert (string/find "a.janet" (value guarded `(tool/glob :path "src")`)))
  (assert (string/find "refused for an untrusted turn" (failure guarded `(tool/write "u.txt" :content "x")`)))
  (assert (string/find "refused for an untrusted turn" (failure guarded `(tool/bash "true")`)))
  # Patterns that overflowed the host's stack, panicked its regex compiler or took all its
  # memory are refused (or matched) without harming the host; the same in the host itself.
  (defn search-call [pattern] (string/format "(cap/call \"search\" %j \"ten.txt\" \"\" \"\" \"\" \"5\")" pattern))
  (def hostile ["x{9000000000}" "a{9223372036854775808,}" (string "a" (string/repeat "{2}" 30))
                (string (string/repeat "(?:" 5000) "a" (string/repeat ")" 5000)) (string "a" (string/repeat "*" 8000))])
  (each pattern hostile
    (assert (string/find "invalid pattern" (failure guarded (search-call pattern))) pattern)
    (assert (= "native/regex-find: invalid pattern" (try (native/regex-find pattern "a") ([err] err))) pattern))
  (assert (= "" (value guarded (search-call (string "(" (string/join (map |(string "x" $ "y") (range 1000)) "|") ")"))))
          "a long alternation compiles without the optimizer")
  (assert (string/has-prefix? "#10 " (value guarded (search-call `^l\w{2}e`))) "bounded repeats still match")
  # A search keeps one file's content at a time, not every file it read until the reply.
  (os/mkdir (string root "/bulk"))
  (def bulk-file (string/repeat (string (string/repeat "abcdefghij" 7) "\n") 60000))
  (for i 0 24 (spit (string root "/bulk/f" i ".txt") bulk-file))
  (defn peak-kb [] (scan-number (get (peg/match '(* (thru "VmHWM:") (any (set " \t")) (<- :d+)) (slurp "/proc/self/status")) 0)))
  (def before (peak-kb))
  (assert (= "" (value guarded `(cap/call "search" "zzz" "bulk" "" "" "" "5")`)))
  (assert (< (- (peak-kb) before) 40000) (string "searching 100 MB raised the host's peak by " (- (peak-kb) before) " KB"))
  (each name (os/dir (string root "/bulk")) (os/rm (string root "/bulk/" name)))
  (close-eval-session guarded)

  # open-agent offers them beside eval by default; :tools :eval leaves eval alone, and
  # :edit-mode :hashline selects the hashline edit (and the reads that go with it).
  (defn agent-tools [config]
    (def a (open-agent (merge {:registry (standard-registry) :provider :openai :model "m" :root root :access :read} config)))
    (defer ((a :close)) (get-in a [:agent :tools])))
  (assert (deep= (sort @[;ast-names "bash" "edit" "eval" "glob" "grep" "read" "recall" "task" "todo" "wait" "write"])
                 (sort (keys (agent-tools {})))))
  (assert (deep= @["eval" "recall"] (sort (keys (agent-tools {:tools :eval})))))
  (assert (deep= @["bash" "read"] (sort (keys (agent-tools {:allow-tools ["read" "bash"]})))) "--tools")
  (assert (empty? (agent-tools {:allow-tools []})) "--no-tools")
  (assert (deep= @[[:input :string true]] (map |(slice $ 0 3) (get-in (agent-tools {:edit-mode :hashline}) ["edit" :params]))))
  # read resolves the skill:// and rule:// URLs the system prompt names (internal-urls
  # skill-protocol.ts, rule-protocol.ts), with line selectors; unknown names list what there is.
  (def skill-home (string root "/skill-home"))
  (each [rel text] [[".omp/skills/demo/SKILL.md" "---\ndescription: Demo skill\n---\nStep one\nStep two\n"]
                    [".omp/skills/demo/ref.md" "Reference text\n"]
                    [".omp/rules/db.md" "---\ndescription: Database rules\n---\nUse migrations.\n"]
                    ["outside.txt" "secret\n"]]
    (var dir skill-home)
    (os/mkdir dir)
    (each part (slice (string/split "/" rel) 0 -2) (set dir (string dir "/" part)) (os/mkdir dir))
    (spit (string skill-home "/" rel) text))
  # A link out of the skill is not followed: the host checks the real path.
  (os/symlink skill-home (string skill-home "/.omp/skills/demo/up"))
  (defer (remove-tree skill-home)
    (def internal (open-agent {:registry (standard-registry) :provider :openai :model "m" :root skill-home :access :read}))
    (defer ((internal :close))
      (defn text-of [path] (get-in (run-tool (get-in internal [:agent :tools]) {:id "r" :name "read" :arguments {:path path}}) [:content 0 :text]))
      (assert (string/find "skill://<name>" (get-in internal [:agent :system])) "the prompt names skill://")
      (assert (= "---\ndescription: Demo skill\n---\nStep one\nStep two" (text-of "skill://demo")) (text-of "skill://demo"))
      (assert (= "Step two\n" (text-of "skill://demo:raw:5-5")) (text-of "skill://demo:raw:5-5"))
      (assert (= "Step two\n" (text-of "SKILL://demo:raw:5-5")) "the scheme is case-insensitive")
      (assert (= "Reference text" (text-of "skill://demo/ref.md")))
      (assert (= "Use migrations." (text-of "rule://db")))
      (assert (string/find "Unknown skill: nope\nAvailable: " (text-of "skill://nope")) (text-of "skill://nope"))
      (assert (string/find "demo" (text-of "skill://nope")))
      (assert (string/find "File not found: skill://demo/missing.md" (text-of "skill://demo/missing.md")))
      (assert (string/find "File not found: skill://demo/../../../outside.txt" (text-of "skill://demo/../../../outside.txt")))
      (assert (string/find "File not found: skill://demo/up/outside.txt" (text-of "skill://demo/up/outside.txt"))
              (text-of "skill://demo/up/outside.txt"))
      (assert (string/find "Unknown rule: nope\nAvailable: " (text-of "rule://nope"))))
    # A session given its own prompt lists no skills, so it hosts no reads of them.
    (def plain (open-agent {:registry (standard-registry) :provider :openai :model "m" :root skill-home :access :read :system "x"}))
    (defer ((plain :close)) (assert (nil? (get-in plain [:session :handlers "internal-read"])))))
  # The whole tool schema list of OMP sessions, as the first request sends it, against a
  # snapshot (OMP_BLESS=1 rewrites it): read/write access; shell with the web, questions,
  # worktrees, proposals and hashline; a synchronous task.
  (def bundled (filter |(= "bundled" ($ :source)) (discover-agents root)))
  (def schemas
    (seq [config :in [{:access :write}
                      {:access :shell :web true :ask (fn [_ _] nil) :worktrees (string root "/wt") :edit-mode :hashline
                       :store (open-generations (string root "/generations"))}
                      {:access :shell :web true :task-async false :settings @{"web_search.enabled" true}}]]
      (tool-specs (agent-tools (merge {:agents bundled} config)))))
  (def snapshot "tests/fixtures/omp-tool-schemas.json")
  (when (os/getenv "OMP_BLESS") (spit snapshot (json-encode schemas)))
  (assert (= (string (slurp snapshot)) (json-encode schemas)) "tool schemas differ from the snapshot")

  # read of an image: an image block, the bytes kept by the host as the cell's attachment.
  (def png (string "\x89PNG\r\n\x1A\n" (string/repeat "\0\x01" 40)))
  (spit (string root "/pixel.png") png)
  (def image-session (session :read))
  (def image-tools (coding-tools (session-evaluator image-session) :attachment |(native/session-attachment (image-session :id) $)))
  (def image-read (run-tool image-tools {:id "i" :name "read" :arguments {:path "pixel.png"}}))
  (assert (not (image-read :error)) (get-in image-read [:content 0 :text]))
  (assert (deep= [{:type :text :text "Read image file [image/png]"} {:type :image :mime "image/png" :data (base64-encode png)}]
                 (tuple ;(image-read :content))) (string/format "%q" image-read))
  (assert (nil? (native/session-attachment (image-session :id) 1)) "an attachment is taken once")
  (assert (= "\x89PNG\r\n" (value image-session `(tool/read "pixel.png:1:raw")`)) "a raw read is the bytes")
  (assert (string/find ":type :image" (value image-session `(tool/read "pixel.png")`)) "a cell gets the blocks")
  (spit (string root "/huge.png") (string png (string/repeat "\0" (* 20 1024 1024))))
  (assert (string/find "Image file too large: 20.0MB exceeds 20.0MB limit."
                       (failure image-session `(tool/read "huge.png")`)))
  (os/rm (string root "/huge.png"))
  (close-eval-session image-session)
  (assert (= "aGk=" (base64-encode "hi")))
  (assert (= "YWJj" (base64-encode "abc")))
  (assert (= "" (base64-encode "")))

  # read of a URL: reader-mode text under a header, :raw as sent, line windows (served on
  # loopback, which run-tests.sh allows with OMP_WEB_ALLOW_LOOPBACK).
  (def origin (string "http://127.0.0.1:" (or (os/getenv "OMP_TEST_PORT") "18471")))
  (def server (os/spawn [(os/getenv "OMP_BIN") "agent/json.janet" "tests/http-server.janet"] :p))
  (defer (do (os/proc-kill server) (os/proc-wait server))
    (var ready false)
    (for attempt 0 200
      (unless ready
        (set ready (= 200 ((http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)))
        (unless ready (os/sleep 0.025))))
    (assert ready "fixture server did not start")
    (def web (open-eval-session :timeout 20 :limits {:root root :access :read :web true}))
    (defn read-url [path] (value web (string/format "(tool/read %j)" path)))
    (assert (= (string "URL: " origin "/page\nContent-Type: text/html\nMethod: local\n---\n\n# Fixture & page\n\n# Title\n\nBody text.\n\nNext page (/next)")
               (read-url (string origin "/page"))))
    (assert (= `<html><head><title>Fixture &amp; page</title></head><body><h1>Title</h1><p>Body text.</p><a href="/next">Next page</a></body></html>`
               (read-url (string origin "/page:raw"))))
    (def long (read-url (string origin "/long.txt")))
    (assert (string/has-prefix? (string "URL: " origin "/long.txt\nContent-Type: text/plain\nMethod: raw\n---\n\nrow 1\n") long) long)
    (assert (string/has-suffix? (string "row 295\n\n[Showing lines 1-300 of 405. Use " origin "/long.txt:301- to continue]") long) long)
    (assert (= (string "row 9\nrow 10\nrow 11\nrow 12\nrow 13\nrow 14\n\n[386 more lines in file. Use " origin "/long.txt:20- to continue]")
               (read-url (string origin "/long.txt:15-16"))) "line windows count the header's 5 lines")
    (assert (= "row 398\nrow 399\nrow 400" (read-url (string origin "/long.txt:-2"))))
    (assert (= (string "URL: " origin "/binary\nContent-Type: application/octet-stream\nMethod: binary\n---\n\n[Binary content: application/octet-stream, 3B] " origin "/binary")
               (read-url (string origin "/binary"))))
    (assert (= (string "URL: " origin "/gone\nContent-Type: text/html\nMethod: failed\nNotes: HTTP 404\n---\n\n# Gone\n\nNo such page.")
               (read-url (string origin "/gone"))))
    (assert (string/has-prefix? (string "URL: " origin "/page\nContent-Type: text/html\n")
                                (read-url (string "http:/127.0.0.1:" (or (os/getenv "OMP_TEST_PORT") "18471") "/page:1")))
            "http:/ is repaired")
    (def web-tools (coding-tools (session-evaluator web) :attachment |(native/session-attachment (web :id) $)))
    (def fetched (run-tool web-tools {:id "u" :name "read" :arguments {:path (string origin "/pixel.png")}}))
    (assert (deep= [{:type :text :text (string "URL: " origin "/pixel.png\nContent-Type: image/png\nMethod: image\n---\n\nFetched image content (image/png).")}
                    {:type :image :mime "image/png" :data (base64-encode "\x89PNG\r\n\x1A\nfixture")}]
                   (tuple ;(fetched :content))) (string/format "%q" fetched))
    (failure web `(tool/read "https://")`)
    (close-eval-session web)
    (def offline (session :read))
    (assert (string/find "web" (failure offline (string/format "(tool/read %j)" (string origin "/page")))))
    (close-eval-session offline))
  (print "OMP tool fixtures passed"))
