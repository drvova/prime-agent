# Language servers (agent/lsp.janet): positions, edits and formats; the registry; the
# client against a fixture server (tests/fixtures/lsp-server.janet) run as a native helper;
# the lsp tool in cells (edits written through the native write path); and, when clangd is
# on PATH (e.g. `nix shell nixpkgs#clang-tools`), a smoke test against it.

(def tmp (or (os/getenv "TMPDIR") "/tmp"))
(defn fresh-dir [name]
  (def dir (string tmp "/omp-lsp-" name "-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
  (os/mkdir dir)
  (os/realpath dir))
(defn remove-tree [p]
  (when (= :directory (os/lstat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/lstat p) (os/rm p)))
(defn starts? [s prefix] (string/has-prefix? prefix s))
(defn raises [f] (try (do (f) nil) ([err] (string (if (table? err) (or (err :message) (err :lsp-timeout)) err)))))

# --- positions, symbols, edits, formats ----------------------------------------------------

(assert (= "file:///tmp/a%20b/%C3%A9.c" (lsp-uri "/tmp/a b/é.c")))
(assert (= "/tmp/a b/é.c" (lsp-uri-path (lsp-uri "/tmp/a b/é.c"))))
(assert (= "/a/c" (normalize-path "/a/b" "../c")))
(assert (= "src/x.c" (lsp-display-path "/p" "/p/src/x.c")))
(assert (= "/q/x.c" (lsp-display-path "/p" "/q/x.c")))
(def wide "é😀 x")
(assert (= 4 (lsp-column wide 7 "utf-16")) "é is one unit, 😀 two")
(assert (= 3 (lsp-column wide 7 "utf-32")))
(assert (= 7 (lsp-column wide 7 "utf-8")))
(assert (= 7 (lsp-byte-offset wide 4 "utf-16")))
(assert (= 2 (lsp-byte-offset wide 1 "utf-16")))
(assert (= (length wide) (lsp-byte-offset wide 99 "utf-16")) "clamped to the line")

(assert (deep= ["#name" 2] (lsp-parse-symbol "#name#2")))
(assert (deep= ["foo" 1] (lsp-parse-symbol "foo")))
(assert (= 7 (lsp-symbol-column "foobar foo" 1 "foo")) "whole words for identifiers")
(assert (= 4 (lsp-symbol-column "foo(foo)" 1 "foo#2")))
(assert (= 2 (lsp-symbol-column "  x = 1" 1 nil)) "the first non-blank without a symbol")
(assert (= 0 (lsp-symbol-column "a FOO" 1 "a")))
(assert (= 2 (lsp-symbol-column "a FOO" 1 "foo")) "case-insensitive as a fallback")
(assert (= "Symbol \"zz\" not found on line 1" (raises |(lsp-symbol-column "abc" 1 "zz"))))
(assert (= "Symbol \"foo\" occurrence 3 is out of bounds on line 1 (found 2)" (raises |(lsp-symbol-column "foo foo" 1 "foo#3"))))
(assert (deep= [2 4] (lsp-find-symbol "x\ndef foo\n" "foo" "f.c")))
(assert (= "Symbol \"nope\" not found in f.c" (raises |(lsp-find-symbol "x" "nope" "f.c"))))

(defn edit [l1 c1 l2 c2 text] {:range {:start {:line l1 :character c1} :end {:line l2 :character c2}} :newText text})
(assert (= "one TWO three\nfour 5\n" (lsp-apply-edits "one two three\nfour five\n" [(edit 0 4 0 7 "TWO") (edit 1 5 1 9 "5")] "utf-16")))
(assert (= "é😀 y\n" (lsp-apply-edits "é😀 x\n" [(edit 0 4 0 5 "y")] "utf-16")) "UTF-16 columns")
(assert (= "ab" (lsp-apply-edits "" [(edit 0 0 0 0 "a") (edit 0 0 0 0 "b")] "utf-8")) "inserts at one place keep their order")
(assert (= "Xc\r\nd" (lsp-apply-edits "abc\r\nd" [(edit 0 0 0 2 "X")] "utf-16")))
(assert (= "X" (lsp-apply-edits "a" [(edit 0 0 0 1 "X") (edit 0 0 0 1 "X")] "utf-8")) "identical edits collapse")
(assert (= "overlapping LSP edits: 1:1-1:4 conflicts with 1:2-1:3; LSP produced inconsistent edits"
           (raises |(lsp-apply-edits "abcdef" [(edit 0 0 0 3 "x") (edit 0 1 0 2 "y")] "utf-8"))))

(assert (= "a.c:3:5 [error] [clang] use of undeclared identifier (E12)"
           (lsp-format-diagnostic {:range {:start {:line 2 :character 4}} :severity 1 :source "clang" :code "E12"
                                   :message "use of undeclared identifier\nfor further information visit https://x\nhttps://y"} "a.c")))
(assert (= "a.c:1:1 [hint] x" (lsp-format-diagnostic {:range {:start {:line 0 :character 0}} :severity 4 :message "x"} "a.c")))
(assert (= "2 error(s), 1 warning(s)" (lsp-diagnostics-summary [{:severity 1} {} {:severity 2}])))
(assert (= "no issues" (lsp-diagnostics-summary [])))
(assert (= "# src/\n## a.c\n  1:1 [error] x\n  2:1 [error] y\n## b.c\n  1:1 [warning] z"
           (lsp-grouped-diagnostics ["src/a.c:1:1 [error] x" "src/a.c:2:1 [error] y" "src/b.c:1:1 [warning] z"])))
(assert (= "{\n  \"a\": [\n    1,\n    {}\n  ],\n  \"b\": [\n    null\n  ]\n}" (lsp-pretty-json @{:a [1 @{}] "b" [nil]}))
        "JSON.stringify(value, null, 2), keys sorted")
(assert (deep= @[{:uri "u" :range :r} {:uri "t" :range :s}]
               (lsp-locations [{:uri "u" :range :r} {:targetUri "t" :targetSelectionRange :s :targetRange :x}])))
(assert (= "a\n\nb" (lsp-hover-text ["a" {:language "c" :value "b"}])))

# --- registry -------------------------------------------------------------------------------

(def bin (os/getenv "OMP_BIN"))
(def here (os/realpath "."))
(def server-args [(string here "/agent/json.janet") (string here "/tests/fixtures/lsp-server.janet")])
(def home (fresh-dir "home"))
(def project (fresh-dir "project"))
(def nested (fresh-dir "nested"))
# --- a real server, when present ------------------------------------------------------------

(defn clangd-smoke []
 (if-let [clangd (lsp-resolve-command "clangd" (os/cwd))]
  (let [dir (fresh-dir "clangd")
        lsp (new-lsp :home dir :agent-dir dir)]
    (defer (do (lsp-close lsp) (remove-tree dir))
      (spit (string dir "/compile_flags.txt") "-std=c11\n")
      (spit (string dir "/Makefile") "all:\n")
      (spit (string dir "/main.c") "static int twice(int x) { return 2 * x; }\nint main(void) {\n  return twice(missing);\n}\n")
      (defn run [args] ((lsp-operation lsp dir (merge {:timeout 120} args) 150) :text))
      (def diagnostics (run {:action "diagnostics" :file "main.c"}))
      (assert (string/find "[error]" diagnostics) diagnostics)
      (assert (string/find "3:16" diagnostics) diagnostics)
      (def definition (run {:action "definition" :file "main.c" :line 3 :symbol "twice"}))
      (assert (starts? definition "Found 1 definition(s):\n  main.c:1:12") definition)
      (def hover (run {:action "hover" :file "main.c" :line 1 :symbol "twice"}))
      (assert (string/find "twice" hover) hover)
      (assert (starts? (run {:action "status"}) "Language servers: clangd (ready)"))
      (print "LSP clangd smoke test passed")))
  (print "LSP clangd smoke test skipped: clangd is not on PATH")))

# The fixtures, then the smoke test, one after the other (one form: a later top-level
# form would run while this one waits).
(do
(defer (each d [home project nested] (remove-tree d))
  (os/mkdir (string home "/.omp"))
  (os/mkdir (string home "/.omp/agent"))
  # The user's YAML adds a server and turns one of OMP's off; the project's JSON overrides.
  (spit (string home "/.omp/agent/lsp.yml")
        (string "servers:\n  toy:\n    command: " bin "\n    args: [" (string/join server-args ", ") "]\n"
                "    fileTypes: [.toy]\n    rootMarkers: [toy.json]\n    settings:\n      toy:\n        greeting: hello\n"
                "  clangd:\n    disabled: true\n"))
  (os/mkdir (string project "/.omp"))
  (spit (string project "/.omp/lsp.json")
        (json-encode {:toy {:settings {:toy {:greeting "hi"}}}
                      :ghost {:command "omp-no-such-server" :fileTypes ["ghost"] :rootMarkers ["toy.json"]}
                      :broken {:args ["x"]}}))
  (spit (string project "/toy.json") "{}")
  (spit (string project "/lib.toy") "def helper\n  def inner\nhelper\n")
  (spit (string project "/main.toy") "helper\nuse bad\nmeh helper\né😀 helper\n")
  (spit (string project "/notes.txt") "text\n")

  (def config (lsp-load-config project :home home :agent-dir (string home "/.omp/agent")))
  (assert (deep= @["toy"] (sort (keys (config :servers)))) (string/format "%j" (keys (config :servers))))
  (assert (= bin (get-in config [:servers "toy" :resolved])))
  (assert (= "hi" (get-in config [:servers "toy" :settings "toy" "greeting"])) "the project overrides the user")
  (assert (get-in config [:unresolved "ghost"]))
  (assert (get-in config [:nested "rust-analyzer"]) "OMP's servers are there, waiting for their markers")
  (assert (nil? (get-in config [:nested "clangd"])) "disabled by the user")
  (assert (deep= @["LSP server 'broken' is missing command, fileTypes or rootMarkers"] (config :errors)))
  (assert (deep= @["toy"] (map first (lsp-servers-for-file config (string project "/main.toy")))))
  (assert (empty? (lsp-servers-for-file config (string project "/notes.txt"))))
  (assert (= "/bin/sh" (lsp-resolve-command "sh" project "/bin")))
  (assert (nil? (lsp-resolve-command "omp-no-such-server" project)))

  # --- the client against the fixture server ------------------------------------------------
  (def lsp (new-lsp :home home :agent-dir (string home "/.omp/agent")))
  (defn run [args &opt cancel]
    (def reply (lsp-operation lsp project args 60 cancel))
    (or (reply :text) reply))
  (defer (lsp-close lsp)
    (assert (starts? (run {:action "status"}) "Language servers: toy (configured, not started)\n  note:"))
    (assert (= "No language server for .ghost:\n  ghost: `omp-no-such-server` not found on PATH"
               (run {:action "hover" :file "x.ghost" :line 1})))
    (assert (= "No language server handles .txt files" (run {:action "hover" :file "notes.txt" :line 1})))
    (assert (= "Error: file parameter required. Use `*` for workspace scope where supported." (run {:action "hover"})))

    (def expected-diagnostics "1 error(s), 1 warning(s):\n# main.toy\n  2:5 [error] [toy] bad word (E1)\n  3:1 [warning] meh word")
    (assert (= expected-diagnostics (run {:action "diagnostics" :file "main.toy"})))
    # Unchanged on disk: the server is made to publish again (it echoes versions: reopened).
    (assert (= expected-diagnostics (run {:action "diagnostics" :file "main.toy"})))
    (assert (= "OK" (run {:action "diagnostics" :file "lib.toy"})))
    (assert (= (string "✘ main.toy: 1 error(s), 1 warning(s)\n# main.toy\n  2:5 [error] [toy] bad word (E1)\n  3:1 [warning] meh word\n"
                       "✔ lib.toy: no issues")
               (run {:action "diagnostics" :file "main.toy;lib.toy"})))
    (assert (starts? (run {:action "status"}) "Language servers: toy (ready)"))

    (assert (= "Found 1 definition(s):\n  lib.toy:1:5\n    1: def helper\n    2:   def inner"
               (run {:action "definition" :file "main.toy" :line 3 :symbol "helper"})))
    (assert (= "helper at line 1:\nFound 1 definition(s):\n  lib.toy:1:5\n    1: def helper\n    2:   def inner"
               (run {:action "definition" :file "main.toy" :symbol "helper"})))
    # Columns are UTF-16 here: the symbol after é😀 is at unit 4 (byte 7).
    (assert (= "**helper**: a toy symbol" (run {:action "hover" :file "main.toy" :line 4 :symbol "helper"})))
    (assert (= "No hover information" (run {:action "hover" :file "main.toy" :line 4 :symbol "é"})))
    (assert (= "LSP error: Symbol \"zzz\" not found on line 4" (run {:action "hover" :file "main.toy" :line 4 :symbol "zzz"})))
    (assert (= (string "Found 5 reference(s):\n"
                       "  lib.toy:1:5\n    1: def helper\n    2:   def inner\n"
                       "  lib.toy:3:1\n    2:   def inner\n    3: helper\n    4: \n"
                       "  main.toy:1:1\n    1: helper\n    2: use bad\n"
                       "  main.toy:3:5\n    2: use bad\n    3: meh helper\n    4: é😀 helper\n"
                       "  main.toy:4:5\n    3: meh helper\n    4: é😀 helper\n    5: ")
               (run {:action "references" :file "main.toy" :line 1 :symbol "helper"}))
            (run {:action "references" :file "main.toy" :line 1 :symbol "helper"}))
    (assert (= "symbol is required for project-aware references; pass symbol=<name>, optionally symbol#N for repeated occurrences"
               (raises |(run {:action "references" :file "main.toy" :line 1}))))
    (assert (= "Symbols in lib.toy:\n⟲ helper @ line 1\n  • inner @ line 2" (run {:action "symbols" :file "lib.toy"})))
    (assert (= "Symbols matching \"inn\" in lib.toy:\n• inner @ line 2 (in helper)" (run {:action "symbols" :file "lib.toy" :query "inn"})))
    (assert (= "Found 1 symbol(s) matching \"help\":\n  ⟲ helper @ lib.toy:1:5" (run {:action "symbols" :file "*" :query "help"})))
    (assert (= "No configured language server for .toy supports type_definition:\n  toy: does not implement textDocument/typeDefinition"
               (run {:action "type_definition" :file "main.toy" :line 1 :symbol "helper"})))
    (assert (= "Rename preview:\n  lib.toy: 2 edits\n  main.toy: 3 edits"
               (run {:action "rename" :file "lib.toy" :line 1 :symbol "helper" :new_name "assist" :apply false})))
    (assert (= "Error: new_name parameter required for rename" (run {:action "rename" :file "lib.toy" :line 1 :symbol "helper"})))
    (assert (starts? (run {:action "capabilities"}) "toy:\n  capabilities: {\n    \"codeActionProvider\": true,"))

    # The server's requests were answered: configuration (from the settings), a progress token.
    (def state (json-decode (string/slice (run {:action "request" :query "toy/state"}) (length "toy ← toy/state:\n"))))
    (assert (deep= @[@{:greeting "hi"} "hi" nil] (state :configuration)) (string/format "%j" (state :configuration)))
    (assert (= "created" (state :progress-token)))
    (assert (nil? (state :client-name)) "UTF-16 columns, as OMP's")
    (assert (= (lsp-uri project) (state :root)))
    (assert (= "Error: invalid JSON in payload: invalid JSON" (run {:action "request" :query "toy/state" :payload "{"})))
    (assert (starts? (run {:action "request" :query "toy/nope"})
                                "LSP error from toy on toy/nope: Unhandled method toy/nope (-32601)\n  params: {}"))

    # A deadline or a cancel abandons the request and tells the server.
    (assert (= "LSP request timed out after 1s. The server may still be indexing; try again or pass timeout=<larger>."
               (raises |(run {:action "request" :query "toy/hold" :timeout 1}))))
    (def cancel @{:cancelled false})
    (def held (ev/chan 1))
    (ev/go (fn [] (ev/give held (raises |(run {:action "request" :query "toy/hold"} cancel)))))
    (ev/sleep 0.2)
    (put cancel :cancelled true)
    (assert (= "cancelled" (ev/take held)))
    (def told (json-decode (string/slice (run {:action "request" :query "toy/state"}) (length "toy ← toy/state:\n"))))
    (assert (= 2 (length (told :cancelled))) (string/format "%j" (told :cancelled)))

    (assert (= "Reloaded toy" (run {:action "reload" :file "main.toy"})))
    (assert (= "Reloaded toy" (run {:action "reload" :file "*"})))

    # One client per (server, root): a project whose markers are below the cwd gets its own.
    (os/mkdir (string nested "/sub"))
    (spit (string nested "/sub/toy.json") "{}")
    (spit (string nested "/sub/x.toy") "def y\nbad\n")
    (def other (lsp-operation lsp nested {:action "request" :file "sub/x.toy" :query "toy/state"} 60))
    (assert (string/find (string "\"root\": \"" (lsp-uri (string nested "/sub")) "\"") (other :text)) (other :text))
    (assert (= 2 (length (lsp :clients))))

    # --- the tool in cells: edits go through the session's native write path ---------------
    (def owner (open-eval-session :timeout 60 :handlers (lsp-handlers lsp project) :limits {:root project :access :shell}))
    (defer (close-eval-session owner)
      (defn value [code]
        (def reply (eval-in-session owner code))
        (assert (reply :ok) (string code " => " (reply :error)))
        (reply :value))
      (defn failure [code]
        (def reply (eval-in-session owner code))
        (assert (not (reply :ok)) (string code " should fail"))
        (reply :error))
      (assert (= "Applied rename:\n  Applied 2 edit(s) to lib.toy\n  Applied 3 edit(s) to main.toy"
                 (value `(tool/lsp "rename" :file "lib.toy" :line 1 :symbol "helper" :new_name "assist")`)))
      (assert (= "def assist\n  def inner\nassist\n" (string (slurp (string project "/lib.toy")))) (string (slurp (string project "/lib.toy"))))
      (assert (= "assist\nuse bad\nmeh assist\né😀 assist\n" (string (slurp (string project "/main.toy")))))
      (assert (starts? (value `(tool/lsp "references" :file "main.toy" :line 1 :symbol "assist")`) "Found 5 reference(s)")
              "documents follow the disk")
      (assert (= "2 code action(s):\n  0: [quickfix] Replace bad with good (preferred)\n  1: [source.stamp] Stamp the file"
                 (value `(tool/lsp "code_actions" :file "main.toy" :line 2 :symbol "bad")`)))
      (assert (= "1 code action(s):\n  0: [source.stamp] Stamp the file"
                 (value `(tool/lsp "code_actions" :file "main.toy" :line 2 :query "source")`)))
      (assert (= "Applied \"Replace bad with good\":\n  Workspace edit:\n    Applied 1 edit(s) to main.toy"
                 (value `(tool/lsp "code_actions" :file "main.toy" :line 2 :apply true :query "replace")`)))
      (assert (= "assist\nuse good\nmeh assist\né😀 assist\n" (string (slurp (string project "/main.toy")))))
      # A command whose edit the server sends back through workspace/applyEdit.
      (assert (= "Applied \"Stamp the file\":\n  Workspace edit:\n    Applied 1 edit(s) to main.toy\n  Executed command(s):\n    toy.stamp"
                 (value `(tool/lsp "code_actions" :file "main.toy" :line 2 :apply true :query "stamp")`)))
      (assert (starts? (string (slurp (string project "/main.toy"))) "stamped\nassist\n"))
      (assert (= "✔ lib.toy: no issues\n✘ main.toy: 1 warning(s)\n# main.toy\n  4:1 [warning] meh word"
                 (value `(tool/lsp "diagnostics" :file "*.toy")`)) (value `(tool/lsp "diagnostics" :file "*.toy")`))
      (assert (string/find "action must be one of" (failure `(tool/lsp "explode")`)))
      (assert (string/find "timeout must be from 5 to 300" (failure `(tool/lsp "status" :timeout 1)`)))
      (assert (string/find "unknown or null field color" (failure `(tool/lsp "status" :color 1)`))))
    (def reader (open-eval-session :timeout 10 :limits {:root project :access :write}))
    (defer (close-eval-session reader)
      (assert (string/find "unknown capability request" ((eval-in-session reader `(tool/lsp "status")`) :error))))

    # Assembly: the tool and the hosted operation come with :shell access only.
    (each [access granted] [[:shell true] [:write false]]
      (def a (open-agent {:registry (standard-registry) :provider :openai :model "m" :root project :access access :lsp lsp}))
      (defer ((a :close))
        (assert (= granted (truthy? (get-in a [:agent :tools "lsp"]))) (string access))
        (assert (= granted (truthy? (get-in a [:session :handlers "lsp"]))) (string access))))
    (def a (open-agent {:registry (standard-registry) :provider :openai :model "m" :root project :access :shell :lsp lsp}))
    (defer ((a :close))
      (assert (starts? ((get-in a [:agent :tools "lsp" :run]) @{:action "status"}) "Language servers: toy (ready)"))))
  (assert (empty? (lsp :clients)) "closing shuts every client down")
  (print "LSP fixtures passed"))
(clangd-smoke))
