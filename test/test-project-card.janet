# The project card, from pa-core project_card's tests.
(use ./harness)
(import ../src/project_card :as project-card)
(import ../src/spill :as spill)
(import ../src/std/json :as json)
(import ../src/log :as log)
(import ../src/session :as session)
(import ../src/reuse :as reuse)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-card-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(var n 0)
(defn fresh [] (++ n) (def d (string tmp "/" n)) (os/mkdir d) d)

(defn write [root name text]
  (def parts (string/split "/" name))
  (var dir root)
  (each p (slice parts 0 -2) (set dir (string dir "/" p)) (os/mkdir dir))
  (spit (string root "/" name) text))

(defn repository []
  (def root (fresh))
  (write root "Cargo.toml" "[workspace]\nmembers = [\"crates/*\"]\n")
  (write root "crates/core/src/lib.rs" "pub fn f() {}\n")
  (write root "crates/core/Cargo.toml" "[package]\nname = \"core\"\n")
  (write root "web/package.json" "{}")
  (write root "package.json" `{"scripts": {"build": "tsc -p .", "test": "vitest run", "lint": "eslint ."}}`)
  (write root "Makefile" ".PHONY: check\ncheck: fmt\n\tcargo fmt\ntest-e2e:\n\t./e2e.sh\nVERSION := 1\n")
  (write root ".github/workflows/ci.yml"
         "jobs:\n  ci:\n    steps:\n      - run: make check\n      - run: |\n          multi\n      - run: cargo test --workspace\n")
  root)

(deftest the-card-is-derived-from-manifests-makefile-and-ci
  (is= {:build @["cargo build" "npm run build"]
        :test @["cargo test" "npm test" "make test-e2e"]
        :check @["npm run lint" "make check" "cargo test --workspace"]
        :dirs @["crates/ (2 files)" "web/ (1 files)"]
        :details (string "npm run build: tsc -p .\nnpm run test: vitest run\nnpm run lint: eslint .\n"
                         "make check\nmake test-e2e\nci: make check\nci: cargo test --workspace\n"
                         "dir: crates/ (2 files)\ndir: web/ (1 files)\n")}
       (project-card/derive (repository))))

(deftest the-next-session-starts-with-the-stored-card-and-learned-commands
  (def repo (repository))
  (def agent (fresh))
  (def first-card (project-card/card repo agent))
  (put first-card :derived (project-card/derive repo))
  (is= @[true true nil true]
       (map |(project-card/observe first-card $) ["cargo test -p core" "cargo test -p core" "ls -la" "make check"]))
  (project-card/save first-card)
  (def next-card (project-card/load (project-card/card repo agent) 5))
  (def spill-dir (fresh))
  (is= (string "# Project card\n\nDerived from this repository's manifests, Makefile, and CI, plus the commands sessions here ran; the full detail is out:"
               (spill/id-of ((project-card/derive repo) :details)) " (page it with output-read).\n"
               "- Build: `cargo build`, `npm run build`\n"
               "- Test: `cargo test`, `npm test`, `make test-e2e`\n"
               "- Checks: `npm run lint`, `make check`, `cargo test --workspace`\n"
               "- Key dirs: crates/ (2 files), web/ (1 files)\n"
               "- Run here before: `cargo test -p core` (2×), `make check` (1×)")
       (project-card/render next-card spill-dir)))

(deftest a-hanging-store-never-holds-the-session-start
  # A FIFO with no writer blocks its reader: the load gives up at its budget.
  (def agent (fresh))
  (def c (project-card/card (fresh) agent))
  (os/mkdir (string agent "/project-cards"))
  (os/execute ["mkfifo" (c :store)] :px)
  (def started (os/clock :monotonic))
  (project-card/load c)
  (is (< (- (os/clock :monotonic) started) 5) "the load waited on the hung store")
  (is= nil (project-card/render c)))

(deftest a-refresh-stores-the-card-for-the-next-session-and-skips-home
  (def repo (repository))
  (def agent (fresh))
  (is= true (project-card/refresh (project-card/card repo agent) "/elsewhere"))
  (def path (project-card/store-path agent repo))
  (def deadline (+ (os/clock :monotonic) 30))
  (while (not (os/stat path))
    (when (> (os/clock :monotonic) deadline) (error "the card was never stored"))
    (ev/sleep 0.01))
  (is (string/find "- Build: `cargo build`" (project-card/render (project-card/load (project-card/card repo agent) 5))))
  (def home-agent (fresh))
  (is= nil (project-card/refresh (project-card/card repo home-agent) repo)))

(deftest a-sessions-cells-feed-the-card-and-the-reuse-ledger
  # A cell's build command teaches the project card; its read of a tracked
  # skill's SKILL.md is a use of that skill, its write of a new one under a
  # skills/ directory the skill's creation.
  (def project (fresh))
  (def agent (fresh))
  (write agent "skills/review/SKILL.md" "---\nname: review\ndescription: Review a change.\n---\nRead the diff.\n")
  (def st (log/open (string agent "/agent.wal")))
  (def s (session/open st "s" {:dir agent :create true :cwd project :model "faux"
                              :script @[{:code (string/format "(bash \"make --version\") (fs-read %j) (fs-write \"skills/fresh/SKILL.md\" \"x\")"
                                                              (string agent "/skills/review/SKILL.md"))}
                                        {:text "Done."}]}))
  (session/turn st s "go")
  (session/close s)
  (defn learned [] (try (get-in (json/decode (slurp (project-card/store-path agent project))) [:commands (keyword "make --version")])
                     ([_] nil)))
  (def deadline (+ (os/clock :monotonic) 30))
  (while (not (and (learned) (reuse/record-of st "skill/fresh") (pos? (get (reuse/record-of st "skill/review") :uses 0))))
    (when (> (os/clock :monotonic) deadline) (error "the cell's notices never reached the card and the ledger"))
    (ev/sleep 0.01))
  (is= [1 1 "s"] [(learned) ((reuse/record-of st "skill/review") :uses)
                  (get-in (reuse/record-of st "skill/fresh") [:created :session])])
  (log/close st))

(os/execute ["rm" "-rf" tmp] :p)
(report)
