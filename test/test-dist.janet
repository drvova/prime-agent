# The release archive (scripts/package-janet.sh over the binary and shims
# `make janet-native` built): the field's layout and checksum file, a
# deterministic archive, the release verification (an installed archive's
# print turn and daemon), the binary running from its extracted payload with
# no Janet of its own (from another working directory), and the whole path a
# user takes: install.sh from a loopback channel, `prime-agent update` to a
# newer release, and the installer's rollback.

(use ./harness)
(import ./release_fixtures :as rf)
(import ../src/std/json :as json)
(import ../src/cli/registry :as registry)

# Every directory the tests make lives under one root, removed at the end.
(def tmp-root (temp-dir "dist-root"))
(os/setenv "TMPDIR" tmp-root)

(def version registry/version)
(def build (string rf/root "/build"))

(defn- package [out]
  (rf/run ["sh" (string rf/root "/scripts/package-janet.sh") "--bin-dir" build "--version" version "--out-dir" out]))

(def out (temp-dir "dist"))
(def packaged (package out))
(def archive-name (string "prime-agent-" version "-" rf/plat ".tar.gz"))
(def archive (string out "/" archive-name))

(deftest the-archive-keeps-the-fields-layout-and-checksums
  (is= 0 (packaged :code))
  (def members (string/split "\n" (string/trim ((rf/run ["tar" "-tzf" archive]) :out))))
  # What installers already in the field require at the archive's root.
  (each f ["prime-agent" "package.json" "install.sh" "prime-agent-runtime/pyproject.toml"
           "prime-agent-runtime/src/rlm/repl.py" "theme/prime.json" "export-html/template.html"
           "photon_rs_bg.wasm" "PHOTON-LICENSE.md" "skills/" "LICENSE" "README.md" "THIRD-PARTY-NOTICES.txt"
           "src/main.janet" "build/tls.so" "build/slice.so" "build/tty.so" "build/fs.so" "build/socket.so"]
    (is (index-of f members) (string f " is in the archive")))
  (is= (string (rf/sha256-hex archive) "  " archive-name "\n") (string (slurp (string out "/SHA256SUMS"))))
  (def manifest (json/decode (slurp (string out "/manifest.json")) :string))
  (is= {"version" (string "v" version) "platform" rf/plat "file" archive-name "sha256" (rf/sha256-hex archive)}
       (table/to-struct (tabseq [k :in ["version" "platform" "file" "sha256"]] k (get-in manifest ["binaries" 0 k]))))
  (def x (temp-dir "dist-x"))
  (rf/run ["tar" "-xzf" archive "-C" x])
  (is= version ((json/decode (slurp (string x "/package.json")) :string) "version"))
  # The packed skills are the Janet kernel's built-in texts.
  (is= (sort (os/dir (string rf/root "/src/builtin-skills"))) (sort (os/dir (string x "/skills"))))
  (is (string/find "```janet" (slurp (string x "/skills/edit/SKILL.md"))))
  (is= "10468181565c56004c867f3a4af96f89a0ef5a63a72f2b5fb12c1f1992a3615c" (rf/sha256-hex (string x "/photon_rs_bg.wasm")))
  # Packaging the same inputs again gives the same bytes.
  (def again (temp-dir "dist-again"))
  (is= 0 ((package again) :code))
  (is= (rf/sha256-hex archive) (rf/sha256-hex (string again "/" archive-name))))

(deftest the-builds-catalog-snapshots-ship-at-the-root
  # What `bundle_catalog.py generate --out <bin-dir>` wrote beside the binary.
  (def bin (temp-dir "dist-bin"))
  (def snap-out (temp-dir "dist-snap"))
  (def x (temp-dir "dist-snap-x"))
  (defer (os/execute ["rm" "-rf" bin snap-out x] :p)
    (each f ["prime-agent" "tls.so" "slice.so" "tty.so" "fs.so" "socket.so"]
      (os/symlink (string build "/" f) (string bin "/" f)))
    (spit (string bin "/models.bundled.json") `{"version":1,"models":[]}`)
    (spit (string bin "/mcp-services.bundled.json") `{"services":[]}`)
    (is= 0 ((rf/run ["sh" (string rf/root "/scripts/package-janet.sh") "--bin-dir" bin "--version" version
                     "--out-dir" snap-out]) :code))
    (rf/run ["tar" "-xzf" (string snap-out "/" archive-name) "-C" x])
    (is= [`{"version":1,"models":[]}` `{"services":[]}`]
         [(string (slurp (string x "/models.bundled.json"))) (string (slurp (string x "/mcp-services.bundled.json")))])))

# What release.yml and janet.yml run on every built archive
# (scripts/verify-janet-archive.sh): installed with install.sh into a
# temporary HOME, its launcher's --version, --help, bootstrap flag, a faux
# print turn with a kernel cell, and the daemon (started, a turn through it,
# status at the release version, shutdown --force). A person runs it on
# their own machine too: an agent dir their environment names is left alone.
(deftest the-release-verification-passes-on-the-archive
  (def own (temp-dir "dist-own-agent"))
  (is= [{:code 0 :out (string "verified " archive-name " with install.sh\n") :err ""} []]
       [(rf/run ["sh" (string rf/root "/scripts/verify-janet-archive.sh") archive version "install.sh"]
                {"PRIME_AGENT_DIR" own})
        (tuple/slice (os/dir own))]))

(deftest the-binary-runs-from-its-payload-in-any-working-directory
  (def x (temp-dir "dist-run"))
  (rf/run ["tar" "-xzf" archive "-C" x])
  (def work (temp-dir "dist-work"))
  (defn in-work [& args]
    (rf/run ["sh" "-c" "cd \"$0\" && exec \"$@\"" work (string x "/prime-agent") ;args]
            {"HOME" work "PRIME_AGENT_DIR" (string work "/agent") "PATH" "/usr/bin:/bin"}))
  # The release binary sends to the product's analytics endpoint (Rust's
  # release profile; the harness keeps it offline); a checkout's run sends nowhere.
  (is= {:code 0 :err "" :out (string "Telemetry is off (forced off by PI_OFFLINE).\n"
                                     "Endpoint: https://api.primeintellect.ai/api/v1/agent-analytics/events\n"
                                     "Installation id: not created yet\n")}
       (in-work "telemetry" "status"))
  # HTTPS loads the payload's TLS shim, not one under the working directory:
  # against a plain-HTTP port the handshake is what fails.
  (def plain (rf/channel "0.0.1" @{"0.0.1" (rf/fake-archive work "0.0.1")}))
  (defer (:close (plain :server))
    (def https-base (string "https://127.0.0.1:" (in (net/localname (plain :server)) 1)))
    (def r (rf/run ["sh" "-c" "cd \"$0\" && exec \"$@\"" work (string x "/prime-agent") "update" "--check"]
                   {"HOME" work "PRIME_AGENT_DIR" (string work "/agent") "PRIME_AGENT_DOWNLOAD_BASE_URL" https-base}))
    (is= 1 (r :code))
    (is (not (string/find "TLS shim not available" (r :err))) (r :err))
    (is (string/find "Error: " (r :err)))))

(deftest install-update-and-rollback-from-a-channel
  (def home (temp-dir "dist-e2e"))
  (def next-version "99.0.0")
  (def releases @{version archive next-version (rf/fake-archive home next-version)})
  (def env {"HOME" home "PRIME_AGENT_RUST_PREFIX" (string home "/.local") "PRIME_AGENT_ALLOW_HTTP" "1"
            "PRIME_AGENT_DIR" (string home "/agent")})
  (def launcher (string home "/.local/bin/prime-agent"))
  (def first-channel (rf/channel version releases))
  (defer (:close (first-channel :server))
    (def r (rf/run ["sh" (string rf/root "/install.sh")]
                   (merge env {"PRIME_AGENT_DOWNLOAD_BASE_URL" (first-channel :base)})))
    (is= 0 (r :code))
    (is (string/find (string "Installed prime-agent " version) (r :err)))
    (is= {:code 0 :out (string version "\n") :err ""} (rf/run [launcher "--version"]))
    (is= 0 ((rf/run [launcher "update" "--check"] (merge env {"PRIME_AGENT_DOWNLOAD_BASE_URL" (first-channel :base)})) :code)))
  (def next-channel (rf/channel next-version releases))
  (defer (:close (next-channel :server))
    (def u (rf/run [launcher "update"] (merge env {"PRIME_AGENT_DOWNLOAD_BASE_URL" (next-channel :base)})))
    (is= 0 (u :code))
    (is (string/find (string "Updated to " next-version) (u :out)))
    (is= (string next-version "\n") ((rf/run [launcher "--version"]) :out))
    (def back (rf/run ["sh" (string rf/root "/install.sh") "--rollback"]
                      (merge env {"PRIME_AGENT_DOWNLOAD_BASE_URL" (next-channel :base)})))
    (is= 0 (back :code))
    (is= {:code 0 :out (string version "\n") :err ""} (rf/run [launcher "--version"]))))

(os/execute ["rm" "-rf" tmp-root] :p)
(report)
