# The project card: a compact summary of how to build, test and check the
# project, its key directories, and the commands its sessions ran, put in the
# system prompt's dynamic tail so a session starts knowing what it would
# otherwise spend its first rounds discovering (pa-core `project_card`).
#
# The card is derived from the repository (Cargo, npm, Python and Go
# manifests, the Makefile, CI workflow `run:` steps, the top-level
# directories) plus learned commands (the build/test commands this project's
# cells ran, counted). The full detail behind it pages out to the session's
# spill store, and the card names its handle.
#
# It never sits on the first-paint path: a session reads the card the
# previous refresh stored (`<agent dir>/project-cards/<project hash>.json`)
# under a short budget, and a background thread re-derives and stores it for
# the next session. A project seen for the first time gets no card until
# then. The card stays in the dynamic tail, never the cached static prefix.

(import ./std/json :as json)
(import ./std/sha256 :as sha256)
(import ./std/gitignore :as gitignore)
(import ./spill :as spill)
(use ./std/deadline)

(def max-card-chars "Characters of the rendered card." 1500)
(def shown-commands "Commands shown per line." 4)
(def kept-commands "Learned commands kept." 32)
(def shown-dirs "Key directories shown." 8)
(def max-counted-files "Files counted per project." 20000)
(def load-budget "Seconds a session start waits for the stored card." 0.05)
(def schema 1)

(def- learnable
  (peg/compile
    ~(* (+ "cargo" "make" "just" "npm" "pnpm" "yarn" "bun" "npx" "pytest" "uv" "tox" "go" "tsc" "ruff" "mypy"
           (* "python" (any (+ (range "09") ".")) (some (set " \t")) "-m" (some (set " \t"))
              (+ "pytest" "unittest" "mypy")))
        (some (set " \t")) (if-not (set " \t\r\n") 1))))
(def- make-target (peg/compile ~(* (<- (* (range "az" "AZ") (any (+ (range "az" "AZ" "09") (set "_.-"))))) (any (set " \t")) ":" (not "="))))
(def- ci-run (peg/compile ~(* (any (set " \t")) (? (* "-" (some (set " \t")))) "run:" (any (set " \t")) (not (set "|>")) (<- (some 1)))))

(defn store-path
  "Where agent dir `dir` keeps the card of the project at `root`."
  [dir root]
  (string dir "/project-cards/" (string/slice (sha256/digest root) 0 16) ".json"))

(defn- push-unique [list command] (unless (index-of command list) (array/push list command)))

(defn- file? [path] (= :file (os/stat path :mode)))

(defn- count-files
  ```Files under each top-level directory of `root` (hidden entries, .git and
  what the root's .gitignore/.ignore ignore are skipped), at most
  max-counted-files files walked.```
  [root]
  (def rules (seq [name :in [".gitignore" ".ignore"]
                   :let [p (string root "/" name)] :when (file? p)
                   line :in (string/split "\n" (slurp p))
                   :let [r (gitignore/rule line)] :when r]
               r))
  (def counts @{})
  (var seen 0)
  (def stack @[""])
  (while (and (not (empty? stack)) (< seen max-counted-files))
    (def rel (array/pop stack))
    (each name (sort (or (try (os/dir (if (empty? rel) root (string root "/" rel))) ([_] nil)) []))
      (def path (if (empty? rel) name (string rel "/" name)))
      (def mode (os/lstat (string root "/" path) :mode))
      (unless (or (string/has-prefix? "." name) (gitignore/ignored? rules path (= mode :directory))
                  (>= seen max-counted-files))
        (case mode
          :directory (array/push stack path)
          :file (do (++ seen)
                  (unless (empty? rel)
                    (def top (first (string/split "/" path)))
                    (put counts top (inc (get counts top 0)))))
          nil))))
  counts)

(defn derive
  ```What the repository at `root` says: {:build :test :check :dirs :details},
  commands by purpose, `dir/ (N files)` largest first, and the full detail.
  Blocking: reads a few files and counts files.```
  [root]
  (def build @[])
  (def test @[])
  (def check @[])
  (def details @"")
  (defn read [name] (when (file? (string root "/" name)) (slurp (string root "/" name))))
  (when (file? (string root "/Cargo.toml"))
    (push-unique build "cargo build")
    (push-unique test "cargo test"))
  (when-let [package (read "package.json")]
    (def runner (cond (file? (string root "/pnpm-lock.yaml")) "pnpm" (file? (string root "/yarn.lock")) "yarn" "npm"))
    (def doc (try (json/decode package :string) ([_] nil)))
    (def scripts (when (dictionary? doc) (get doc "scripts")))
    (when (dictionary? scripts)
      # In the order the file lists them (a decoded object keeps none).
      (def from (or (string/find `"scripts"` package) 0))
      (def at |(or (string/find (json/encode-string $) package from) math/int-max))
      (each name (sort-by at (keys scripts))
        (def body (scripts name))
        (buffer/push details runner " run " name ": " (if (string? body) body "") "\n")
        (def command (string runner " run " name))
        (cond
          (= name "build") (push-unique build command)
          (= name "test") (push-unique test (string runner " test"))
          (index-of name ["lint" "check" "typecheck" "format:check"]) (push-unique check command)))))
  (when-let [pyproject (read "pyproject.toml")]
    (when (or (string/find "pytest" pyproject) (= :directory (os/stat (string root "/tests") :mode)))
      (push-unique test (if (file? (string root "/uv.lock")) "uv run pytest" "pytest"))))
  (when (file? (string root "/go.mod"))
    (push-unique build "go build ./...")
    (push-unique test "go test ./...")
    (push-unique check "go vet ./..."))
  (when-let [makefile (read "Makefile")]
    (each line (string/split "\n" makefile)
      (when-let [[name] (peg/match make-target line)]
        (def command (string "make " name))
        (buffer/push details command "\n")
        (cond
          (string/find "test" name) (push-unique test command)
          (or (string/find "build" name) (= name "all")) (push-unique build command)
          (some |(string/find $ name) ["check" "lint" "fmt" "clippy" "deny" "typecheck"]) (push-unique check command)))))
  (def workflows (string root "/.github/workflows"))
  (each file (sort (or (try (os/dir workflows) ([_] nil)) []))
    (when-let [text (try (slurp (string workflows "/" file)) ([_] nil))]
      (each line (string/split "\n" text)
        (when-let [[run] (peg/match ci-run line)]
          (def command (string/trim (string/trimr run) "\"'"))
          (buffer/push details "ci: " command "\n")
          (when (and (<= (length command) 100) (not (string/find "${{" command)))
            (push-unique check command))))))
  (def dirs (sort (pairs (count-files root))
                  (fn [a b] (if (= (a 1) (b 1)) (< (a 0) (b 0)) (> (a 1) (b 1))))))
  (each [dir n] dirs (buffer/push details "dir: " dir "/ (" (string n) " files)\n"))
  {:build build :test test :check check
   :dirs (map (fn [[dir n]] (string dir "/ (" n " files)")) (take shown-dirs dirs))
   :details (string details)})

(defn card
  "The card of the project at `root`, stored under agent dir `dir`: its state, empty until loaded."
  [root dir]
  @{:root root :store (store-path dir root) :derived nil :commands @{}})

(defn save
  "Write the card's state to its store, replaced whole."
  [c]
  (def path (c :store))
  (os/mkdir (string/slice path 0 (last (string/find-all "/" path))))
  (def tmp (string path ".tmp-" (string/join (map |(string/format "%02x" $) (os/cryptorand 4)))))
  (spit tmp (json/encode {:schema schema :derived (c :derived) :commands (c :commands)}))
  (os/rename tmp path))

(defn load
  ```Read the stored card into `c`, waiting at most `budget` seconds (a slow
  disk leaves the session without a card, never later): its learned commands
  add to what `c` counts, and its derived part is taken when `c` has none.```
  [c &opt budget]
  (def ch (ev/thread-chan 1))
  (def path (c :store))
  (ev/thread (fn [] (ev/give ch (try (let [d (json/decode (slurp path))] (when (= (get d :schema) schema) d))
                                   ([_] nil))))
             nil :n)
  (def stored (within (or budget load-budget) |(ev/take ch)))
  (when (dictionary? stored)
    (eachp [command n] (or (stored :commands) {})
      (put (c :commands) (string command) (+ n (get (c :commands) (string command) 0))))
    (unless (c :derived)
      (when-let [d (stored :derived)]
        (when (dictionary? d) (put c :derived d)))))
  c)

(defn refresh
  ```Re-derive the card on a background thread and store it for the next
  session; never for the filesystem root or the home directory `home`,
  which are no project. Returns at once: whether a refresh started. A
  refresh that fails leaves the stored card as it was (it is a cache).```
  [c home]
  (def root (c :root))
  (def commands (table/to-struct (c :commands)))
  (def store (c :store))
  (unless (or (= root "/") (= root home))
    (ev/thread (fn [] (try (save @{:store store :derived (derive root) :commands commands}) ([_] nil)))
               nil :n)
    true))

(defn observe
  "Learn one command a cell ran (only build/test/check shapes count); returns whether it counted."
  [c command]
  (def command (string/trim (first (string/split "\n" command))))
  (when (and (<= (length command) 120) (peg/match learnable command))
    (put (c :commands) command (inc (get (c :commands) command 0)))
    (while (> (length (c :commands)) kept-commands)
      (def rarest (first (sort (pairs (c :commands)) (fn [a b] (if (= (a 1) (b 1)) (< (a 0) (b 0)) (< (a 1) (b 1)))))))
      (put (c :commands) (rarest 0) nil))
    true))

(defn learn
  ```Learn one command a session's cell ran (`observe`) and, when it counted,
  store the card for the next session on a background thread: never waits.
  A card that has not derived its part yet keeps the stored one (the
  session's refresh may have written it meanwhile). Returns whether it
  counted.```
  [c command]
  (when (observe c command)
    (def store (c :store))
    (def derived (c :derived))
    (def commands (table/to-struct (c :commands)))
    (ev/thread (fn []
                 (def stored (try (json/decode (slurp store)) ([_] nil)))
                 (try (save @{:store store :commands commands
                              :derived (or derived (when (dictionary? stored) (stored :derived)))})
                   ([_] nil)))
               nil :n)
    true))

(defn render
  ```The card for the prompt's dynamic tail, or nil when nothing is known
  yet. Its full detail pages out to `spill-dir` (when given).```
  [c &opt spill-dir]
  (def derived (or (c :derived) {}))
  (def learned (sort (pairs (c :commands)) (fn [a b] (if (= (a 1) (b 1)) (< (a 0) (b 0)) (> (a 1) (b 1))))))
  (def known (some |(not (empty? (get derived $ []))) [:build :test :check :dirs]))
  (when (or known (not (empty? learned)))
    (def out @"# Project card\n\nDerived from this repository's manifests, Makefile, and CI, plus the commands sessions here ran")
    (def details (get derived :details ""))
    (when (and spill-dir (not (empty? details)))
      (buffer/push out "; the full detail is " spill/handle-prefix (spill/spill spill-dir details)
                   " (page it with output-read)"))
    (buffer/push out ".")
    (each [label key] [["Build" :build] ["Test" :test] ["Checks" :check]]
      (def list (get derived key []))
      (unless (empty? list)
        (buffer/push out "\n- " label ": " (string/join (map |(string "`" $ "`") (take shown-commands list)) ", "))))
    (unless (empty? (get derived :dirs []))
      (buffer/push out "\n- Key dirs: " (string/join (derived :dirs) ", ")))
    (unless (empty? learned)
      (buffer/push out "\n- Run here before: "
                   (string/join (map (fn [[command n]] (string "`" command "` (" n "×)")) (take shown-commands learned)) ", ")))
    (def text (string out))
    (def starts (seq [i :range [0 (length text)] :when (not= 0x80 (band (text i) 0xC0))] i))
    (if (> (length starts) max-card-chars)
      (string (string/slice text 0 (starts max-card-chars)) "…")
      text)))
