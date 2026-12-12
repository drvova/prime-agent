# The session changes panel (pa-tui `session_changes/`), pure: the files
# and their counts, a file's diff, the scope switch, an attached diff in the
# editor and `tui session changes` once per action.
(use ./harness)
(import ../src/tui/app :as app)
(import ../src/tui/editor :as editor)
(import ../src/tui/screens :as screens)
(import ../src/tui/changes_view :as changes-view)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-tui-changes-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn- press [a & ks] (each k ks (app/key a k)) a)
(defn- texts [lines] (map (fn [l] (string/trimr (string/join (map first l)))) lines))
(def seen "Every effect the answers took." @[])
(defn- answer
  "Answer the panel's newest session.changes call with `r`; the call's params."
  [a r]
  (def es (app/take-effects a))
  (array/concat seen es)
  (def c (last (filter |(and (= (first $) :call) (= ($ 1) "session.changes")) es)))
  (app/reply a (c 3) true r)
  (table/to-struct (c 2)))

(def files [{:path "src/a.janet" :added 3 :removed 1} {:path "logo.png" :added nil :removed nil}])
(def diff "diff --git a/src/a.janet b/src/a.janet\n@@ -1 +1,3 @@\n-old\n+new\n+more\n+lines\n")

(deftest the-panel-lists-the-files-shows-a-diff-and-attaches-it
  (def a (app/make {:cwd tmp :model "faux" :env {}}))
  (app/attach a "s1" {:model "faux" :messages []})
  (app/take-effects a)
  (press a "alt+g")
  (is= {:scope "turn"} (answer a {:scope "turn" :files files}))
  (def s (screens/top a))
  (is= @["Changes · this turn" "  2 files · +3 -1" "› src/a.janet  +3 -1" "  logo.png     +bin -bin"]
       (array/slice (texts ((s :render) s a 60 20)) 0 4))
  (press a "enter")
  (is= {:scope "turn" :path "src/a.janet"} (answer a {:scope "turn" :files files :diff diff}))
  (def shown (texts ((s :render) s a 60 20)))
  (is= @["Changes › src/a.janet" "  +3 -1" "diff --git a/src/a.janet b/src/a.janet" "@@ -1 +1,3 @@" "-old" "+new"]
       (array/slice shown 0 6))
  # Left goes back to the list; t switches to the whole session.
  (press a "left" "t")
  (is= {:scope "session"} (answer a {:scope "session" :files [(files 0)]}))
  (press a "a")
  (answer a {:scope "session" :files [(files 0)] :diff diff})
  (is= nil (screens/top a))
  (is= (changes-view/attachment (files 0) diff) (editor/submit-text (a :editor)))
  (is= "src/a.janet: +3 -1\n```diff\ndiff --git a/src/a.janet b/src/a.janet\n@@ -1 +1,3 @@\n-old\n+new\n+more\n+lines\n```\n"
       (changes-view/attachment (files 0) diff))
  (is= @["open" "diff" "scope" "attach"]
       (map |(get-in $ [2 :action]) (filter |(= ($ 1) "tui session changes") [;seen ;(app/take-effects a)]))))

(os/rmdir tmp)
