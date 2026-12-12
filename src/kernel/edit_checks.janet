# Edit-then-check (pa-core's `kernel/scheme/native/edit_check.rs`): after
# an edit, the cheapest applicable check for the touched file runs, and its
# diagnostics ride the edit's result, so a broken edit is seen without
# another round.
#
# The check per file: Python gets `ruff check` limited to the fatal rules
# (syntax errors, undefined names) when ruff is installed, else
# `python3 -m py_compile`; Rust gets `cargo check -p <crate>` for the file's
# own crate; TypeScript gets `tsc --noEmit` on the file's project; Go gets
# `go vet` on the file's package. Files outside the session's working
# directory, and other languages, get none.
#
# The edit waits for its check at most the check's learned budget. A check
# that ends in time attaches its diagnostics (or `clean`) to the edit's
# result; a slower one lets the edit return at once and, if it finds
# anything, its diagnostics arrive as a `[bash-done]` notice printed first by
# the session's next cell.
#
# What each check costs and finds is learned per project (decaying averages,
# kept under `<agent dir>/edit-checks/` in the file the Rust kernel writes).
# A check whose cost exceeds its benefit (the model round its diagnostics
# save, weighted by how often it finds any) is dropped, and probed again now
# and then so a project that changes can win it back. Each outcome is
# reported as the fact "edit_check.fact" (a count: never a path, a command
# or output), without waiting.

(import ../types :as types)
(import ../shell :as shell)
(import ../std/json :as json)
(import ../std/toml :as toml)
(import ../std/sha256 :as sha256)

(def- decay "The newest observation's complement: how much the old average weighs." 0.7)
(def- learning-runs "Runs before a check's average decides anything." 3)
(def- round-ms "What a found diagnostic is worth: about one model round saved." 20000)
(def- reprobe-every "A dropped check still runs every this-many skipped edits." 8)
(def- cold-budget-ms 1500)
(def- min-budget-ms 250)
(def- max-budget-ms 3000)
(def- budget-headroom 1.5)
(def- hard-limit "Seconds a check may run before it is killed and counted as failed." 120)
(def- shown-lines 40)
(def- shown-chars 4000)
(def- output-cap (* 256 1024))
(def- schema 1)
(def- ruff-fatal "The fatal ruff rules: syntax errors, undefined names, invalid comparisons and statements." "E9,F63,F7,F82")

(defn stats-file
  ```The file one project's learned stats are kept in under `state-dir`: the
  name the Rust kernel gives it, from a digest of the project's root.```
  [state-dir root]
  (string state-dir "/" (string/slice (sha256/digest root) 0 16) ".json"))

(defn- program [scope name]
  (some (fn [dir]
          (def p (string (if (= dir "") (scope :cwd) dir) "/" name))
          (def st (os/stat p))
          (when (and st (= (st :mode) :file) (not= 0 (band (st :int-permissions) 8r111))) p))
        (string/split ":" (get-in scope [:env "PATH"] ""))))

(defn- dir-of [path] (string/slice path 0 (last (string/find-all "/" path))))

(defn- nearest
  "The nearest directory from `start` up to `root` holding the file `name`."
  [start root name]
  (var dir start)
  (var found nil)
  (while (and (nil? found) dir)
    (if (= :file (os/stat (string dir "/" name) :mode))
      (set found dir)
      (set dir (when (and (not= dir root) (string/has-prefix? root dir)) (dir-of dir)))))
  found)

(defn- choose
  "The cheapest applicable check for `path` (inside `root`): {:kind :argv :cwd}, or nil."
  [scope path root]
  (def dir (dir-of path))
  (def ext (last (string/split "." (last (string/split "/" path)))))
  (case ext
    "py" (if-let [ruff (program scope "ruff")]
           {:kind "ruff" :cwd root
            :argv [ruff "check" "--isolated" "--quiet" "--output-format" "concise" "--select" ruff-fatal path]}
           (when-let [py (or (program scope "python3") (program scope "python"))]
             {:kind "py_compile" :cwd root :argv [py "-m" "py_compile" path]}))
    "rs" (when-let [crate (nearest dir root "Cargo.toml")
                    cargo (program scope "cargo")
                    manifest (try (toml/decode (slurp (string crate "/Cargo.toml"))) ([_] nil))
                    name (get-in manifest ["package" "name"])]
           (when (string? name)
             {:kind "cargo" :cwd root :argv [cargo "check" "--quiet" "--message-format" "short" "-p" name]}))
    "go" (when-let [module (nearest dir root "go.mod") go (program scope "go")]
           {:kind "go_vet" :cwd module
            :argv [go "vet" (if (= dir module) "./." (string "./" (string/slice dir (inc (length module)))))]})
    (when (index-of ext ["ts" "tsx" "mts" "cts"])
      (when-let [project (nearest dir root "tsconfig.json")
                 tsc (or (find |(= :file (os/stat $ :mode))
                               (map |(string $ "/node_modules/.bin/tsc") [project root]))
                         (program scope "tsc"))]
        {:kind "tsc" :cwd root :argv [tsc "--noEmit" "--pretty" "false" "-p" project]}))))

(defn- learned
  "The kernel's learned stats for the project at `root`, read from its file once."
  [ctx root]
  (def K (ctx :kernel))
  (or (K :edit-checks)
      (let [path (when-let [d (ctx :edit-check-dir)] (stats-file d root))
            stored (when path (try (json/decode (slurp path) :string) ([_] nil)))]
        ((put K :edit-checks @{:path path
                              :checks (if (= schema (get stored "schema"))
                                        (tabseq [[kind s] :pairs (get stored "checks" {})] kind (merge s))
                                        @{})}) :edit-checks))))

(defn- worth-running? [s]
  (or (< (s "runs") learning-runs)
      (<= (s "cost_ms") (* (s "found") round-ms))
      (>= (inc (s "skips")) reprobe-every)))

(defn- budget-of [s]
  (/ (if (zero? (s "runs")) cold-budget-ms
       (max min-budget-ms (min max-budget-ms (* budget-headroom (s "cost_ms")))))
     1000))

(defn- note
  "Count one check outcome on the session (a fact, never waited on)."
  [ctx outcome kind]
  (when-let [f (ctx :fact)] (f "edit_check.fact" {:outcome outcome :kind kind})))

(defn- found? [outcome]
  (and (not= 0 (outcome :exit)) (not (empty? (string/trim (outcome :output))))))

(defn- shown
  "The diagnostics shown: the first lines of `output`, bounded, and how many were left out."
  [output]
  (def lines (string/split "\n" (string/trim output)))
  (def text (let [t (string/join (take shown-lines lines) "\n")]
              (string/slice t 0 (min shown-chars (length t)))))
  (def hidden (- (length lines) (length (string/split "\n" text))))
  (if (pos? hidden) (string text "\n[" hidden " more lines]") text))

(defn- finish
  ```Learn from a finished run, keep what was learned and count the run; a
  failed write is replaced by the next one.```
  [ctx store check outcome]
  (def s (get-in store [:checks (check :kind)]))
  (def found (if (found? outcome) 1 0))
  (if (zero? (s "runs"))
    (merge-into s {"cost_ms" (outcome :ms) "found" found})
    (merge-into s {"cost_ms" (+ (* decay (s "cost_ms")) (* (- 1 decay) (outcome :ms)))
                   "found" (+ (* decay (s "found")) (* (- 1 decay) found))}))
  (merge-into s {"runs" (inc (s "runs")) "skips" 0})
  (when-let [path (store :path)]
    (try
      (do (os/mkdir (dir-of path))
        (def tmp (string path ".tmp"))
        (spit tmp (json/encode {"schema" schema "checks" (store :checks)}))
        (os/rename tmp path))
      ([err] (types/scope-log (ctx :scope) :debug "edit check stats were not saved" {:error (string err)}))))
  (note ctx (cond (outcome :failed) :failed (pos? found) :found :clean) (check :kind)))

(defn after-edit
  ```Run the check of the file at `full`, just edited, waiting at most its
  learned budget: the line(s) to attach to the edit's result, or nil when
  the file gets no check, its check was dropped, or it could not run.```
  [ctx full]
  (def scope (ctx :scope))
  (def root (try (os/realpath (scope :cwd)) ([_] nil)))
  (def target (try (os/realpath full) ([_] nil)))
  (when-let [_ (and root target (= :file (os/stat target :mode)) (string/has-prefix? (string root "/") target))
             check (choose scope target root)]
    (def store (learned ctx root))
    (unless (get-in store [:checks (check :kind)])
      (put (store :checks) (check :kind) @{"cost_ms" 0 "found" 0 "runs" 0 "skips" 0}))
    (def s (get-in store [:checks (check :kind)]))
    (unless (worth-running? s)
      (update s "skips" inc)
      (note ctx :skipped (check :kind))
      (break nil))
    (def budget (budget-of s))
    (def label (string/join (check :argv) " "))
    (def done (ev/chan 1))
    (def K (ctx :kernel))
    # The checks still running, which the kernel's close stops.
    (def runs (or (K :edit-check-runs)
                  (let [runs @{}]
                    (unless (K :closers) (put K :closers @[]))
                    (array/push (K :closers)
                                (fn [] (each f (keys runs) (ev/cancel f "kernel closed"))))
                    (put K :edit-check-runs runs)
                    runs)))
    # Set once the edit returned without it: the command its notice names.
    (var late nil)
    (var running nil)
    (set running
      (ev/go (fn []
               (def started (os/clock :monotonic))
               # One stream carries stdout and stderr, so their order is the check's own.
               (def r (shell/run (types/scope-with scope :cwd (check :cwd))
                                 (string "exec 2>&1; exec " (string/join (map shell/sh-quote (check :argv)) " "))
                                 :timeout hard-limit))
               (def out (r :stdout))
               (def outcome {:exit (r :exit) :failed (r :timed-out) :ms (* 1000 (- (os/clock :monotonic) started))
                             :output (string/slice out 0 (min output-cap (length out)))})
               (put runs running nil)
               # Its diagnostics, when it found any, are the next cell's first lines.
               (when (and late (found? outcome))
                 (unless (K :late-notices) (put K :late-notices @[]))
                 (array/push (K :late-notices)
                             (string "[bash-done exit:" (outcome :exit) "]\n\nCommand: " (json/encode late)
                                     "\n\nOutput:\n" (shown (outcome :output)) "\n")))
               (finish ctx store check outcome)
               (ev/give done outcome))
             nil (ev/chan 1)))
    (put runs running true)
    (def outcome (try (ev/with-deadline budget (ev/take done))
                   ([err] (unless (= err "deadline expired") (error err)) nil)))
    (unless outcome
      (note ctx :late (check :kind))
      (set late (string label "  # check after editing " (string/slice target (inc (length root)))))
      (break (string/format "[check: %s · still running after %.1f s; any diagnostics arrive as a [bash-done] notice at the start of the next cell]"
                            label budget)))
    (def seconds (/ (outcome :ms) 1000))
    (cond
      (outcome :failed) nil
      (found? outcome) (string/format "[check: %s · exit %d · %.1f s]\n%s" label (outcome :exit) seconds
                                      (shown (outcome :output)))
      (string/format "[check: %s · clean · %.1f s]" label seconds))))
