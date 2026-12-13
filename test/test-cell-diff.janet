# A cell's diffs and bash commands (src/cell_diff.janet, the scheduler's
# records), ported from pa-core `tools/kernel_cell.rs` and its `diff/`
# tests: each runs a real cell through a session kernel.

(use ./harness)
(import ../src/kernel/worker :as w)
(import ../src/types :as types)
(import ../src/cell_diff :as cell-diff)

(def here (let [f (dyn :current-file)] (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))))
(def test-dir (string/slice here 0 (- (length here) (length "/test-cell-diff.janet"))))
(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-cell-diff-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def root (os/realpath tmp))

(defn cell
  "The result of `code` run as one cell of a kernel in `root`."
  [code]
  (def k (w/open-kernel {:scope (types/make-scope :cwd root :env {"PATH" "/usr/bin:/bin"})
                         :tool-modules [(string test-dir "/../src/tools")]}))
  (defer (w/close-kernel k)
    (w/kernel-eval k code :timeout 60)))

(deftest a-huge-write-keeps-a-bounded-diff-that-still-counts-every-line
  (def r (cell `(def big (string/join (map |(string "line " $ "\n") (range 20000))))
                (fs-write "a.txt" big)
                (fs-write "b.txt" big)
                (fs-write "c.txt" "one\n")`))
  (def kept (string/join (seq [n :range-to [1 4000]] (string/format "+%5d line %d" n (dec n))) "\n"))
  (def cut (string kept "\n… diff cut: 16000 more lines (+16000 -0)"))
  (is= [{:path (string root "/a.txt") :diff cut}
        {:path (string root "/b.txt") :diff cut}
        {:path (string root "/c.txt") :diff "… diff cut: 1 more line (+1 -0)"}]
       (r :diffs))
  (is= [20000 0] (cell-diff/count-changes cut)))

(deftest a-normal-edit-shows-its-whole-diff
  (spit (string root "/e.txt") (string/join (seq [n :range-to [1 30]] (string "line " n "\n"))))
  (def r (cell `(fs-edit "e.txt" "line 15\n" "changed\n")`))
  (is= [{:path (string root "/e.txt")
         :diff (string/join ["    ..." " 11 line 11" " 12 line 12" " 13 line 13" " 14 line 14"
                             "-15 line 15" "+15 changed"
                             " 16 line 16" " 17 line 17" " 18 line 18" " 19 line 19" "    ..."]
                            "\n")}]
       (r :diffs)))

(deftest a-cells-bash-commands-are-summarized
  (def r (cell `(bash "echo one\n\necho two") (bash "true")`))
  (is= {:first "echo one\n\necho two" :count 2 :lines 3} (r :bash-commands)))

(os/execute ["rm" "-rf" tmp] :p)
(report)
