(use ./harness)
(import ../src/shell :as shell)
(import ../src/types :as types)
(import ../src/dsl :as dsl)
(import ../src/tools :as tools)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-tools-" (string/slice (string (os/cryptorand 4)) 0 0) (os/time) (math/floor (* 1000 (os/clock)))))
(os/mkdir tmp)
(def scope (types/make-scope :cwd tmp :env {"PATH" "/usr/bin:/bin" "GREETING" "hello"}))
(def ctx {:scope scope :kernel @{}})
(defn T [tool & args] ((dsl/bind-tool tool ctx) ;args))

(deftest shell-runs-in-the-scope-not-the-process
  (def r (shell/run scope "pwd; echo $GREETING; echo ${HOME:-unset}; echo err >&2; exit 3"))
  (is= {:exit 3 :stdout (string tmp "\nhello\nunset\n") :stderr "err\n" :timed-out false :truncated 0} r)
  (is (not= (os/cwd) tmp)))

(deftest shell-timeout-kills-the-process-group
  (def t0 (os/clock :monotonic))
  (def r (shell/run scope "sleep 30 & sleep 30; echo never" :timeout 0.3))
  (is (r :timed-out))
  (is (< (- (os/clock :monotonic) t0) 5))
  (is= "" (r :stdout)))

(deftest shell-stdin
  (is= "abc" ((shell/run scope "cat" :stdin "abc") :stdout)))

(deftest file-tools
  (is= 12 (T tools/fs-write "d/e/f.txt" "one\ntwo\nfoo\n"))
  (is= "two\nfoo" (T tools/fs-read "d/e/f.txt" :start 2 :limit 2))
  (is= "exact" ((T tools/fs-edit "d/e/f.txt" "two" "TWO") :matched-by))
  (is= "one\nTWO\nfoo\n" (string (slurp (string tmp "/d/e/f.txt"))))
  (throws (T tools/fs-edit "d/e/f.txt" "o" "0") "found 3 occurrences")
  (is= 3 (T tools/fs-edit "d/e/f.txt" "o" "0" :all true))
  (throws (T tools/fs-edit "d/e/f.txt" "zzz" "y") "not found"))

(deftest find-and-grep
  (T tools/fs-write "src/a.janet" "(def x 1)\n# TODO fix\n")
  (T tools/fs-write "src/sub/b.janet" "(def y 2)\n")
  (T tools/fs-write "src/c.txt" "TODO here\n")
  (is= @["src/a.janet" "src/sub/b.janet"] (sort (T tools/fs-find "src/**/*.janet")))
  (is= @["src/a.janet"] (T tools/fs-find "src/*.janet"))
  (is= @[{:path "src/a.janet" :line 2 :text "# TODO fix"}] (T tools/fs-grep "TODO" :glob "**/*.janet"))
  (is= 2 (length (T tools/fs-grep nil :peg "(* \"(def \" (range \"xy\"))"))))

(deftest turn-control
  (def k @{})
  (def c {:scope scope :kernel k})
  ((dsl/bind-tool tools/end-turn c) :message "done")
  (is= "done" (k :end-turn))
  (is= ["a" "b"] ((dsl/bind-tool tools/todo c) :set @["a" "b"])))

(os/execute ["rm" "-rf" tmp] :p)
(report)
