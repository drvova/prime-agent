# prime-agent update: check the channel, download, verify, swap and roll
# back, in both install layouts the field has (the installer's share
# directory and a TypeScript-era managed root), against a channel on a
# loopback port, in temporary directories.

(use ./harness)
(import ./release_fixtures :as rf)
(import ../src/cli/self_update :as self-update)
(import ../src/cli/registry :as registry)
(import ../src/runtime/daemon :as daemon)

(defn- update [exe channel & args]
  (def out @"")
  (def err @"")
  (def code (with-dyns [*out* out *err* err]
              (self-update/run args :executable exe
                               :env {"PRIME_AGENT_DOWNLOAD_BASE_URL" (channel :base) "PRIME_AGENT_ALLOW_HTTP" "1"})))
  {:code code :out (string out) :err (string err)})

(defn- version-of [exe] (string/trim ((rf/run [exe "--version"]) :out)))

(defn- installer-layout
  "An installer-layout install of `archive` (version `version`) under <home>/.local; its executable."
  [home archive version]
  (def share (string home "/.local/share/prime-agent"))
  (os/mkdir (string home "/.local"))
  (os/mkdir (string home "/.local/share"))
  (os/mkdir share)
  (assert (zero? ((rf/run ["tar" "-xzf" archive "-C" share]) :code)))
  (spit (string share "/.prime-agent-install") (string "install-rust.sh channel stable\nversion " version "\n"))
  (string share "/prime-agent"))

(deftest update-swaps-in-the-new-release-keeps-the-old-and-rolls-back-both-ways
  (def home (temp-dir "update-installer"))
  (def releases @{"0.0.1" (rf/fake-archive home "0.0.1") "99.0.0" (rf/fake-archive home "99.0.0")})
  (def exe (installer-layout home (releases "0.0.1") "0.0.1"))
  (def c (rf/channel "99.0.0" releases))
  (defer (:close (c :server))
    (def check (update exe c "--check"))
    (is= 0 (check :code))
    (is (string/find "Latest:   99.0.0" (check :out)))
    (is (string/find "An update is available" (check :out)))
    (def r (update exe c))
    (is= 0 (r :code))
    (is (string/find "Updated to 99.0.0" (r :out)))
    (is= "99.0.0" (version-of exe))
    (def share (string home "/.local/share"))
    (def kept (filter |(string/has-prefix? "prime-agent.old." $) (os/dir share)))
    (is= 1 (length kept))
    (is= "0.0.1" (version-of (string share "/" (first kept) "/prime-agent")))
    (is= (string share "/" (first kept) "\n") (string (slurp (string share "/.prime-agent-install-generations"))))
    # The replaced version was asked to stop its service.
    (is= "0.0.1\n" (string (slurp (string home "/shutdowns"))))
    (is (not (os/stat (string share "/.prime-agent-install.lock"))))
    (is= 0 ((update exe c "--rollback") :code))
    (is= "0.0.1" (version-of exe))
    (is= 0 ((update exe c "--rollback") :code))
    (is= "99.0.0" (version-of exe)))
  # A channel no newer than the running version installs nothing.
  (def older (rf/channel "0.0.1" releases))
  (defer (:close (older :server))
    (is= {:code 0 :out (string "Already up to date (" registry/version ").\n") :err ""} (update exe older))
    # A window's /update hears "nothing to install" as not attempted (75).
    (is= 75 (with-dyns [*out* @""]
              (self-update/run [] :executable exe
                               :env {"PRIME_AGENT_DOWNLOAD_BASE_URL" (older :base) "PRIME_AGENT_ALLOW_HTTP" "1"
                                     self-update/interactive-env "1"})))
    (is= "99.0.0" (version-of exe))))

(deftest an-update-restarts-the-agent-dirs-daemon-as-an-update-onto-the-new-build
  (def home (temp-dir "update-daemon"))
  (def releases @{"0.0.1" (rf/fake-archive home "0.0.1") "99.0.0" (rf/fake-archive home "99.0.0")})
  (def exe (installer-layout home (releases "0.0.1") "0.0.1"))
  (def agent (string home "/agent"))
  # The daemon at the endpoint install-rust.sh's launcher names
  # (PRIME_AGENT_DAEMON_SOCKET), not under the agent dir.
  (def endpoint (string home "/prime-agent-rust-0/daemon.sock"))
  (def d (daemon/start agent :endpoint endpoint))
  (def watcher (daemon/connect agent endpoint))
  (def c (rf/channel "99.0.0" releases))
  (defer (:close (c :server))
    (def out @"")
    (is= 0 (with-dyns [*out* out]
             (self-update/run [] :executable exe :agent-dir agent :endpoint endpoint
                              :env {"PRIME_AGENT_DOWNLOAD_BASE_URL" (c :base) "PRIME_AGENT_ALLOW_HTTP" "1"})))
    (is (string/find "Restarted the background service on the new build" out) out))
  # The window's daemon announced an update's restart, then stopped.
  (var closing nil)
  (ev/with-deadline 20
    (while (def f (ev/take (watcher :events))) (when (= (f :event) "system/closing") (set closing (f :data)))))
  (is= "update" (closing :reason))
  (ev/with-deadline 20 (while (not (d :finished)) (ev/sleep 0.01)))
  # The successor is the new build's, a kept launch on the same agent dir and
  # endpoint; the replaced version was not asked to stop anything.
  (def daemons (string home "/daemons"))
  (ev/with-deadline 20 (while (not (os/stat daemons)) (ev/sleep 0.01)))
  (is= (string "99.0.0 --mode daemon --agent-dir " agent " --daemon-socket " endpoint "\n") (string (slurp daemons)))
  (is= nil (os/stat (string home "/shutdowns"))))

(deftest a-download-the-channel-does-not-vouch-for-is-refused-and-the-install-kept
  (def home (temp-dir "update-refused"))
  (def releases @{"0.0.1" (rf/fake-archive home "0.0.1") "99.0.0" (rf/fake-archive home "99.0.0")})
  (def exe (installer-layout home (releases "0.0.1") "0.0.1"))
  (def c (rf/channel "99.0.0" releases))
  (defer (:close (c :server))
    (put (c :files) (string "/releases/v99.0.0/prime-agent-99.0.0-" rf/plat ".tar.gz") (slurp (releases "0.0.1")))
    (def r (update exe c))
    (is= 1 (r :code))
    (is (string/find "checksum mismatch for prime-agent-99.0.0" (r :err)))
    (put (c :files) "/releases/v99.0.0/SHA256SUMS" (string (string/repeat "0" 64) "  prime-agent-99.0.0-" rf/plat ".tar.gz\n"))
    (def r2 (update exe c))
    (is= 1 (r2 :code))
    (is (string/find "the channel manifest and SHA256SUMS disagree" (r2 :err))))
  (is= "0.0.1" (version-of exe))
  (is= @[] (filter |(string/has-prefix? "prime-agent.old." $) (os/dir (string home "/.local/share")))))

(deftest a-managed-root-is-repointed-and-rolled-back
  (def home (temp-dir "update-managed"))
  (def releases @{"0.0.1" (rf/fake-archive home "0.0.1") "99.0.0" (rf/fake-archive home "99.0.0")})
  (def root (string home "/managed"))
  (def old-sha (rf/sha256-hex (releases "0.0.1")))
  (def old-name (string "0.0.1-" rf/plat "-" old-sha))
  (each d [root (string root "/bin") (string root "/releases") (string root "/releases/" old-name)] (os/mkdir d))
  (spit (string root "/.managed") "prime-agent-native-v1\n")
  (assert (zero? ((rf/run ["tar" "-xzf" (releases "0.0.1") "-C" (string root "/releases/" old-name)]) :code)))
  (os/symlink (string "../releases/" old-name "/prime-agent") (string root "/bin/prime-agent"))
  (def launcher (string root "/bin/prime-agent"))
  (def c (rf/channel "99.0.0" releases))
  (defer (:close (c :server))
    (def r (update (string root "/releases/" old-name "/prime-agent") c))
    (is= 0 (r :code))
    (def new-name (string "99.0.0-" rf/plat "-" (rf/sha256-hex (releases "99.0.0"))))
    (is= (string "../releases/" new-name "/prime-agent") (os/readlink launcher))
    (is= (string "../releases/" old-name "/prime-agent") (os/readlink (string root "/bin/previous")))
    (is= (string (rf/sha256-hex (releases "99.0.0")) "\n")
         (string (slurp (string root "/releases/" new-name "/.archive-sha256"))))
    (is= (string (c :base) "\n") (string (slurp (string root "/releases/" new-name "/.install-source"))))
    (is= "99.0.0" (version-of launcher))
    (def back (update (string root "/releases/" new-name "/prime-agent") c "--rollback"))
    (is= 0 (back :code))
    (is (string/find "Rolled back to 0.0.1" (back :out)))
    (is= "0.0.1" (version-of launcher))))

(deftest a-forced-reinstall-into-a-managed-root-keeps-the-running-release
  # The release directory a forced reinstall of the active version would
  # take is the running one: it gets a suffix of its own instead, and the
  # running release stays whole as the rollback target.
  (def home (temp-dir "update-managed-force"))
  (def releases @{"0.0.1" (rf/fake-archive home "0.0.1")})
  (def root (string home "/managed"))
  (def old-name (string "0.0.1-" rf/plat "-" (rf/sha256-hex (releases "0.0.1"))))
  (def old-dir (string root "/releases/" old-name))
  (each d [root (string root "/bin") (string root "/releases") old-dir] (os/mkdir d))
  (spit (string root "/.managed") "prime-agent-native-v1\n")
  (assert (zero? ((rf/run ["tar" "-xzf" (releases "0.0.1") "-C" old-dir]) :code)))
  (spit (string old-dir "/.install-source") "kept\n")
  (os/symlink (string "../releases/" old-name "/prime-agent") (string root "/bin/prime-agent"))
  (def c (rf/channel "0.0.1" releases))
  (defer (:close (c :server))
    (is= 0 ((update (string old-dir "/prime-agent") c "--force") :code))
    (is= {:launcher (string "../releases/" old-name ".1/prime-agent")
          :previous (string "../releases/" old-name "/prime-agent")
          :kept "kept\n"}
         {:launcher (os/readlink (string root "/bin/prime-agent"))
          :previous (os/readlink (string root "/bin/previous"))
          :kept (string (slurp (string old-dir "/.install-source")))})
    (is= "0.0.1" (version-of (string root "/bin/prime-agent")))))

(deftest a-managed-root-installs-a-local-archive-recording-its-source
  (def home (temp-dir "update-managed-archive"))
  (def releases @{"0.0.1" (rf/fake-archive home "0.0.1") "99.0.0" (rf/fake-archive home "99.0.0")})
  (def root (string home "/managed"))
  (def old-name (string "0.0.1-" rf/plat "-" (rf/sha256-hex (releases "0.0.1"))))
  (def old-dir (string root "/releases/" old-name))
  (each d [root (string root "/bin") (string root "/releases") old-dir] (os/mkdir d))
  (spit (string root "/.managed") "prime-agent-native-v1\n")
  (assert (zero? ((rf/run ["tar" "-xzf" (releases "0.0.1") "-C" old-dir]) :code)))
  (os/symlink (string "../releases/" old-name "/prime-agent") (string root "/bin/prime-agent"))
  (def c (rf/channel "0.0.1" releases))
  (defer (:close (c :server))
    (def exe (string old-dir "/prime-agent"))
    # A managed root needs the source; an http(s) one.
    (is= [1 1] [((update exe c "--archive" (releases "99.0.0")) :code)
                ((update exe c "--archive" (releases "99.0.0") "--source" "ftp://x") :code)])
    (def r (update exe c "--archive" (releases "99.0.0") "--source" "https://example.test/agent"))
    (is= 0 (r :code))
    (def new-name (string "99.0.0-" rf/plat "-" (rf/sha256-hex (releases "99.0.0"))))
    (is= {:launcher (string "../releases/" new-name "/prime-agent")
          :source "https://example.test/agent\n"
          :version "99.0.0"}
         {:launcher (os/readlink (string root "/bin/prime-agent"))
          :source (string (slurp (string root "/releases/" new-name "/.install-source")))
          :version (version-of (string root "/bin/prime-agent"))})))

(deftest an-installer-install-refuses-source-and-forced-local-modes
  (def home (temp-dir "update-installer-flags"))
  (def releases @{"0.0.1" (rf/fake-archive home "0.0.1")})
  (def exe (installer-layout home (releases "0.0.1") "0.0.1"))
  (def c (rf/channel "0.0.1" releases))
  (defer (:close (c :server))
    (is= ["Error: --source only applies to managed installs.\nAn installer install keeps updating from its release channel.\n"
          "Error: --force does not apply to --rollback or --archive.\nTo stop busy daemons first, run \"prime-agent shutdown --force\" and re-run.\n"
          "Error: --source is only valid with --archive.\nRun \"prime-agent help update\" for usage.\n"]
         [((update exe c "--archive" (releases "0.0.1") "--source" "https://x.test") :err)
          ((update exe c "--rollback" "--force") :err)
          ((update exe c "--source" "https://x.test") :err)])))

(deftest an-opaque-build-tag-at-the-same-base-is-never-an-update
  (is= [false false true false true]
       [(self-update/update-candidate? "0.10.0-rust-64f66e3d" "0.10.0-rust-4a8bcb15")
        (self-update/update-candidate? "0.9.5-beta.1986.1.6f413ac" "0.9.5-beta.1986.1.9d2ecd0b")
        (self-update/update-candidate? "0.9.5-beta.1987.1.9d2ecd0b" "0.9.5-beta.1986.1.6f413ac")
        (self-update/update-candidate? "0.9.5-beta.1986.1" "0.9.5-beta.1986")
        (self-update/update-candidate? "0.10.1" "0.10.0-rust-64f66e3d")]))

(deftest a-binary-no-installer-owns-is-not-replaced
  (def home (temp-dir "update-unowned"))
  (def c (rf/channel "99.0.0" @{"99.0.0" (rf/fake-archive home "99.0.0")}))
  (defer (:close (c :server))
    (def loose (string home "/prime-agent"))
    (spit loose "#!/bin/sh\n")
    (def r (update loose c))
    (is= 1 (r :code))
    (is= "Error: This compiled application is not owned by the Prime Agent installer. Update it using its original installer.\n"
         (r :err))
    (is= 1 ((update nil c) :code))))

(report)
