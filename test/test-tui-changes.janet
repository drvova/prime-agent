# The session changes panel (pa-tui `session_changes/`), pure: the ledger
# over the chat's cells (their `details.diffs`, the checks they and the
# user's `!` commands ran), each file's evidence, a file's diffs, the scope
# switch, an attached diff in the editor and `tui session changes` once per
# action with the untested files counted. Ported from pa-tui
# `session_changes/tests.rs`.
(use ./harness)
(import ../src/tui/app :as app)
(import ../src/tui/editor :as editor)
(import ../src/tui/screens :as screens)
(import ../src/tui/changes_ledger :as ledger)
(import ../src/transcript :as transcript)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-tui-changes-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn- press [a & ks] (each k ks (app/key a k)) a)
(defn- texts [lines] (map (fn [l] (string/trimr (string/join (map first l)))) lines))

(defn- cell
  # A cell's call and its result as the transcript keeps them, through the
  # engine's own row writer: `details` is what the kernel recorded.
  [id details &opt output]
  (def row |((transcript/message-row $ {:id id :ms 0}) :message))
  [(row {:role :assistant :text "" :calls [{:id id :code "(work)"}] :usage {}})
   (row {:role :tool :id id :text (or output "") :details details})])

(def a-diff "-1 old\n+1 new\n+2 more")
(def b-diff "+1 b")

(deftest the-ledger-reads-each-files-edits-and-the-checks-after-them
  (def rows [{:role "user" :content "first"}
             ;(cell "c1" {:diffs [{:path (string tmp "/src/a.janet") :diff a-diff}]})
             # A test run of one command whose value is its result: failed.
             ;(cell "c2" {:bashCommands {:first "cargo test" :count 1 :lines 1} :result "{:exit 101 :stdout \"\"}"})
             {:role "user" :content "second"}
             ;(cell "c3" {:diffs [{:path (string tmp "/b.txt") :diff b-diff}
                                  {:path (string tmp "/src/a.janet") :diff "-2 more"}]})
             # The user's build after it: passed.
             {:role "bashExecution" :command "cargo build" :output "" :exitCode 0}])
  (def a (app/make {:cwd tmp :model "faux" :env {}}))
  (app/attach a "s1" {:model "faux" :messages (map |{:message $} rows)})
  (app/take-effects a)
  (def entries (get-in a [:chat :entries]))
  (is= @[{:path (string tmp "/src/a.janet") :added 2 :removed 2 :edits 2 :entries [2 5]
          :evidence {:kind :build :passed true}}
         {:path (string tmp "/b.txt") :added 1 :removed 0 :edits 1 :entries [5]
          :evidence {:kind :build :passed true}}]
       (ledger/summary entries :session))
  (is= {:kind :test :passed false} ((ledger/facts (entries 3)) :check))
  # The test failed after the first edit; the build after the second is the
  # newer evidence, but a test said more had it run then.
  (press a "alt+g")
  (def s (screens/top a))
  (is= @["Changes · this turn" "  2 files · +1 -1"
         "› b.txt        +1 -0  1 edit  built after ✓" "  src/a.janet  +0 -1  1 edit  built after ✓"]
       (array/slice (texts ((s :render) s a 70 20)) 0 4))
  (press a "t")
  (is= @["Changes · whole session" "  2 files · +3 -2"
         "› src/a.janet  +2 -2  2 edits  built after ✓" "  b.txt        +1 -0  1 edit   built after ✓"]
       (array/slice (texts ((s :render) s a 70 20)) 0 4))
  (press a "enter")
  (is= @["Changes › src/a.janet" "  +2 -2 · 2 edits · built after ✓" "-1 old" "+1 new" "+2 more" "    ..." "-2 more"]
       (array/slice (texts ((s :render) s a 70 20)) 0 7))
  (press a "a")
  (is= nil (screens/top a))
  (is= "src/a.janet: 2 edits, +2 -2\n```diff\n-1 old\n+1 new\n+2 more\n...\n-2 more\n```\n"
       (editor/submit-text (a :editor)))
  (is= @[["open" 2 0] ["scope" 2 0] ["diff" 2 0] ["attach" 2 0]]
       (seq [e :in (app/take-effects a) :when (= (e 1) "tui session changes")]
         [(get-in e [2 :action]) (get-in e [2 :files]) (get-in e [2 :untested])])))

(deftest a-late-checks-notice-is-the-evidence-for-the-edit-before-it
  # pa-tui ledger: a `[bash-done]` row's command is a check by its exit
  # code; the Janet kernel prints a late edit check's notice first in the
  # next cell's output, so that cell reports it.
  (def notice (string "[bash-done exit:1]\n\nCommand: "
                      `"cargo check -p a  # check after editing src/a.rs"` "\n\nOutput:\nerror[E0425]\n\n(nothing)"))
  (def a (app/make {:cwd tmp :model "faux" :env {}}))
  (app/attach a "s1" {:model "faux"
                      :messages (map |{:message $} [{:role "user" :content "go"}
                                                    ;(cell "c1" {:diffs [{:path (string tmp "/src/a.rs") :diff b-diff}]})
                                                    ;(cell "c2" {} notice)])})
  (is= @[{:path (string tmp "/src/a.rs") :added 1 :removed 0 :edits 1 :entries [2]
          :evidence {:kind :build :passed false}}]
       (ledger/summary (get-in a [:chat :entries]) :session)))

(deftest a-scope-that-reaches-past-the-loaded-rows-says-so
  # pa-tui session_changes: a snapshot with older rows (`hasMore`) loads part
  # of the session, so the whole session's files are the loaded history's;
  # the turn's prompt is loaded, so the turn's are whole.
  (def a (app/make {:cwd tmp :model "faux" :env {}}))
  (app/attach a "s1" {:model "faux" :hasMore true
                      :messages (map |{:message $} [{:role "user" :content "go"}
                                                    ;(cell "c1" {:diffs [{:path (string tmp "/b.txt") :diff b-diff}]})])})
  (press a "alt+g")
  (def s (screens/top a))
  (is= @["Changes · this turn" "  1 file · +1 -0"] (array/slice (texts ((s :render) s a 70 20)) 0 2))
  (press a "t")
  (is= @["Changes · whole session" "  1 file · +1 -0 · from loaded history"] (array/slice (texts ((s :render) s a 70 20)) 0 2)))

(deftest a-file-no-check-ran-after-is-untested
  (def a (app/make {:cwd tmp :model "faux" :env {}}))
  # The kernel's test summary line passed before the edit; nothing after it.
  (app/attach a "s1" {:model "faux"
                      :messages (map |{:message $}
                                     [{:role "user" :content "go"}
                                      ;(cell "c1" {:bashCommands {:first "make test" :count 1 :lines 1}}
                                              "[tests: cargo · 3 passed · 0 failed]\n")
                                      ;(cell "c2" {:diffs [{:path "/elsewhere/x.rs" :diff "+1 x"}]})])})
  (app/take-effects a)
  (press a "alt+g")
  (def s (screens/top a))
  (is= "› /elsewhere/x.rs  +1 -0  1 edit  no test after" ((texts ((s :render) s a 70 20)) 2))
  (is= @[["open" 1 1]]
       (seq [e :in (app/take-effects a) :when (= (e 1) "tui session changes")]
         [(get-in e [2 :action]) (get-in e [2 :files]) (get-in e [2 :untested])])))

(deftest check-kind-reads-the-commands-a-check-runs
  (is= @[:test :build :test :build :test nil :build :test nil]
       (map ledger/check-kind ["cargo test" "FOO=1 timeout -s KILL 10 cargo +nightly build --release"
                               "ls && make check" "npm run build" "python3 -m pytest -x" "echo cargo test"
                               "/usr/bin/go vet ./..." "cargo build; cargo test" "npm run lint"])))

(os/rmdir tmp)
(report)
