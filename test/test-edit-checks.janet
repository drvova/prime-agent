# Edit-then-check (src/kernel/edit_checks.janet), ported from pa-core's
# `kernel/scheme/native/edit_check.rs` tests: a stand-in `tsc` in the
# project's node_modules answers for the TypeScript check.

(use ./harness)
(import ../src/kernel/worker :as w)
(import ../src/kernel/edit_checks :as edit-checks)
(import ../src/types :as types)
(import ../src/std/json :as json)

(def here (let [f (dyn :current-file)] (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))))
(def test-dir (string/slice here 0 (- (length here) (length "/test-edit-checks.janet"))))
(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-edit-checks-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn project
  "A TypeScript project at `name` whose tsc is `script`; returns its root and its state dir."
  [name script]
  (def root (os/realpath (do (os/mkdir (string tmp "/" name)) (string tmp "/" name))))
  (spit (string root "/tsconfig.json") "{}\n")
  (spit (string root "/app.ts") "let total = 1\n")
  (os/mkdir (string root "/node_modules"))
  (os/mkdir (string root "/node_modules/.bin"))
  (spit (string root "/node_modules/.bin/tsc") (string "#!/bin/sh\n" script "\n"))
  (os/chmod (string root "/node_modules/.bin/tsc") 8r755)
  (def state (string tmp "/" name "-state"))
  (os/mkdir state)
  [root state])

(def facts @[])
(defn open [root state]
  (w/open-kernel {:scope (types/make-scope :cwd root :env {"PATH" "/usr/bin:/bin"})
                  :tool-modules [(string test-dir "/../src/tools")]
                  :edit-check-dir state
                  :on-fact (fn [name props] (array/push facts [name (props :outcome)]))}))

(defn value [k code]
  (def r (w/kernel-eval k code :timeout 30))
  (if (= (r :status) :ok) (parse (r :value)) (error (string/format "%q" r))))

(defn stored [state root] (json/decode (slurp (edit-checks/stats-file state root)) :string))

(deftest a-costly-fruitless-check-is-dropped-then-reprobed-and-what-it-learns-is-kept
  (def [root state] (project "dropped" "exit 0"))
  (spit (edit-checks/stats-file state root)
        `{"schema": 1, "checks": {"tsc": {"cost_ms": 60000.0, "found": 0.0, "runs": 5, "skips": 6}}}`)
  (def k (open root state))
  (array/clear facts)
  (def dropped (value k `((fs-edit "app.ts" "total = 1" "total = 2") :check)`))
  (def probed (value k `((fs-edit "app.ts" "total = 2" "total = 3") :check)`))
  (def learned (get-in (stored state root) ["checks" "tsc"]))
  (is= [nil true 1 6 0 @[["edit_check.fact" :skipped] ["edit_check.fact" :clean]]]
       [dropped (truthy? (string/find " · clean · " probed)) ((stored state root) "schema")
        (learned "runs") (learned "skips") facts])
  (w/close-kernel k))

(deftest a-check-that-finds-diagnostics-in-time-rides-the-edit
  (def [root state] (project "found" "echo 'app.ts(1,5): error TS2322: wrong type'; exit 2"))
  (def k (open root state))
  (def r (value k `(fs-edit "app.ts" "total = 1" "total = 2")`))
  (def label (string root "/node_modules/.bin/tsc --noEmit --pretty false -p " root))
  (is (string/has-prefix? (string "[check: " label " · exit 2 · ") (r :check)))
  (is (string/has-suffix? "]\napp.ts(1,5): error TS2322: wrong type" (r :check)))
  (is (string/has-suffix? (r :check) (r :text)))
  (w/close-kernel k))

(deftest a-late-check-lets-the-edit-return-and-its-diagnostics-open-the-next-cell
  # The learned cost (10 ms) gives the check a 0.25 s wait; it ends only once
  # the test lets it.
  (def [root state] (project "late" "while [ ! -f release ]; do sleep 0.02; done; echo 'app.ts(1,1): error'; exit 1"))
  (spit (edit-checks/stats-file state root)
        `{"schema": 1, "checks": {"tsc": {"cost_ms": 10.0, "found": 1.0, "runs": 1, "skips": 0}}}`)
  (def k (open root state))
  (array/clear facts)
  (def check (value k `((fs-edit "app.ts" "total = 1" "total = 2") :check)`))
  (is (string/has-suffix? "· still running after 0.2 s; any diagnostics arrive as a [bash-done] notice at the start of the next cell]" check))
  (spit (string root "/release") "")
  (def deadline (+ (os/clock :monotonic) 20))
  (while (and (< ((get-in (stored state root) ["checks" "tsc"]) "runs") 2) (< (os/clock :monotonic) deadline))
    (ev/sleep 0.02))
  (def r (w/kernel-eval k `:next` :timeout 30))
  (is= (string "[bash-done exit:1]\n\nCommand: "
               (json/encode (string root "/node_modules/.bin/tsc --noEmit --pretty false -p " root
                                    "  # check after editing app.ts"))
               "\n\nOutput:\napp.ts(1,1): error\n")
       (r :output))
  (is= @[["edit_check.fact" :late] ["edit_check.fact" :found]] facts)
  (w/close-kernel k))

(os/execute ["rm" "-rf" tmp] :p)
(report)
