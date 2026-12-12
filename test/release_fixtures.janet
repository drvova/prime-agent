# Fixtures for the release tests (test-install, test-self-update, test-dist):
# temporary directories, stand-in release archives, a release channel served
# on a loopback port of the test's own, and running programs with captured
# output. Nothing here reaches the network or the real home directory.

(import ../src/std/http :as http)
(import ../src/std/json :as json)
(import ../src/cli/self_update :as self-update)

(def root
  "The checkout's root."
  (let [f (dyn :current-file)
        abs (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))]
    (string/slice abs 0 (- (length abs) (length "/test/release_fixtures.janet")))))

(def plat "This machine's release platform." (self-update/platform))

(def- created @[])

(defn tmpdir
  "A new empty directory under the test temp root, removed by `remove-tmpdirs`."
  [name]
  (def d (string (os/getenv "TMPDIR" "/tmp") "/pa-" name "-" (os/time) "-"
                 (string/join (map |(string/format "%02x" $) (os/cryptorand 4)))))
  (os/mkdir d)
  (array/push created d)
  d)

(defn remove-tmpdirs
  "Remove every directory `tmpdir` made (a test file's last step)."
  []
  (each d created (os/execute ["rm" "-rf" d] :p))
  (array/clear created))

(defn run
  "Run `argv` with `env` added to the environment: {:code :out :err}."
  [argv &opt env]
  (def p (os/spawn argv :pe (merge (os/environ) {"NO_PROXY" "127.0.0.1" "no_proxy" "127.0.0.1"}
                                  (or env {}) {:out :pipe :err :pipe :in :pipe})))
  (:close (p :in))
  (def [out err] [(ev/read (p :out) :all) (ev/read (p :err) :all)])
  (def code (os/proc-wait p))
  (os/proc-close p)
  {:code code :out (string out) :err (string err)})

(defn sha256-hex
  "The SHA-256 of a file, by the system's sha256sum (independent of the code under test)."
  [path]
  (first (string/split " " ((run ["sha256sum" path]) :out))))

(defn fake-archive
  ```A stand-in release archive in `dir`: prime-agent-<version>-<platform>.tar.gz
  whose prime-agent is a script answering `--version` with `reports` (default
  `version`) and recording a `shutdown` call in <dir>/shutdowns and a
  daemon start (`--mode ...`) in <dir>/daemons. Its probe of an earlier
  daemon (`--internal-stop-legacy-daemon`) answers that none listens, unless
  PA_TEST_REAL_BUILD names a command that answers it (the checkout's
  build). Returns its path.```
  [dir version &opt reports]
  (def payload (string dir "/payload-" version))
  (os/mkdir payload)
  (spit (string payload "/prime-agent")
        (string "#!/bin/sh\n"
                "case \"$1\" in\n"
                "  --version) echo " (or reports version) " ;;\n"
                "  shutdown) echo " version " >> " dir "/shutdowns ;;\n"
                "  --mode) echo " version " \"$@\" >> " dir "/daemons ;;\n"
                "  --internal-stop-legacy-daemon) if [ -n \"${PA_TEST_REAL_BUILD:-}\" ]; then exec $PA_TEST_REAL_BUILD \"$@\"; fi; echo stale ;;\n"
                "esac\n"))
  (os/chmod (string payload "/prime-agent") 8r755)
  (spit (string payload "/package.json") (json/encode {:name "prime-agent" :version version}))
  (def archive (string dir "/prime-agent-" version "-" plat ".tar.gz"))
  (assert (zero? ((run ["tar" "-czf" archive "-C" payload "prime-agent" "package.json"]) :code)))
  archive)

(defn channel
  ```A release channel serving `releases` (version -> archive path, the
  first one current) on a loopback port: <base>/stable, <base>/latest.json
  and <base>/releases/v<version>/{<file>,SHA256SUMS}. `overrides` maps a
  path to the body served instead. Returns {:base :server :files}, where
  :files is the mutable path -> body table it serves.```
  [current releases &opt overrides]
  (def files @{})
  (eachp [version archive] releases
    (def file (string "prime-agent-" version "-" plat ".tar.gz"))
    (put files (string "/releases/v" version "/" file) (slurp archive))
    (put files (string "/releases/v" version "/SHA256SUMS") (string (sha256-hex archive) "  " file "\n")))
  (def file (string "prime-agent-" current "-" plat ".tar.gz"))
  (put files "/stable" (string current "\n"))
  (put files "/latest.json"
       (json/encode {:version (string "v" current)
                     :binaries [{:platform plat :file file :sha256 (sha256-hex (releases current))}]}))
  (merge-into files (or overrides {}))
  (def server (http/serve "127.0.0.1" 0 (fn [req]
                                          (if-let [body (files (req :target))]
                                            {:status 200 :body body}
                                            {:status 404 :body "not found"}))))
  {:server server :files files :base (string "http://127.0.0.1:" (in (net/localname server) 1))})
