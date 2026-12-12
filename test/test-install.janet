# install.sh: a fresh install, an upgrade in place with one kept generation,
# rollback both ways, the checks that refuse a bad download, and a local
# archive, in a temporary HOME against a channel on a loopback port.

(use ./harness)
(import ./release_fixtures :as rf)
(import ./fake_ts_daemon :as fake-daemon)

(def installer (string rf/root "/install.sh"))

(defn- install [home channel & args]
  # A leading struct is extra environment (the pre-flight knobs).
  (def [extra args] (if (dictionary? (first args)) [(first args) (slice args 1)] [{} args]))
  (rf/run ["sh" installer ;args]
          # TMPDIR is the test's own: the earlier daemons' sockets the
          # installer probes are under it, never a real one on this machine.
          (merge {"HOME" home "PRIME_AGENT_DOWNLOAD_BASE_URL" (channel :base) "PRIME_AGENT_ALLOW_HTTP" "1"
                  "PRIME_AGENT_RUST_PREFIX" (string home "/.local") "SHELL" "/bin/bash" "TMPDIR" home}
                 extra)))

(defn- installed-version [home]
  (string/trim ((rf/run [(string home "/.local/bin/prime-agent") "--version"]) :out)))

(defn- generations [home]
  (sort (filter |(string/has-prefix? "prime-agent.old." $) (os/dir (string home "/.local/share")))))

(deftest a-fresh-install-publishes-the-payload-and-the-launcher-and-names-the-path
  (def home (rf/tmpdir "install-fresh"))
  (def c (rf/channel "1.0.0" {"1.0.0" (rf/fake-archive home "1.0.0")}))
  (defer (:close (c :server))
    (def r (install home c))
    (is= 0 (r :code))
    (is= "1.0.0" (installed-version home))
    (is= "install-rust.sh channel stable\nversion 1.0.0\n"
         (string (slurp (string home "/.local/share/prime-agent/.prime-agent-install"))))
    (is (string/find (string home "/.local/bin is not on your PATH") (r :err)))
    (is (string/find "~/.bashrc" (r :err)))
    (is= @[] (generations home))
    # The download's leftovers are gone.
    (is= @["prime-agent"] (sort (filter |(not (string/has-prefix? "." $)) (os/dir (string home "/.local/share")))))))

(deftest an-upgrade-keeps-one-generation-stops-the-old-service-and-rolls-back-both-ways
  (def home (rf/tmpdir "install-upgrade"))
  (def releases @{"1.0.0" (rf/fake-archive home "1.0.0")
                  "1.1.0" (rf/fake-archive home "1.1.0")
                  "1.2.0" (rf/fake-archive home "1.2.0")})
  (each v ["1.0.0" "1.1.0" "1.2.0"]
    (def c (rf/channel v releases))
    (defer (:close (c :server))
      (is= 0 ((install home c) :code))
      (is= v (installed-version home))))
  # Each upgrade asked the version it replaced to stop its service.
  (is= "1.0.0\n1.1.0\n" (string (slurp (string home "/shutdowns"))))
  # Exactly one generation survives: the version the last install replaced.
  (def kept (generations home))
  (is= 1 (length kept))
  (is= "install-rust.sh channel stable\nversion 1.1.0\n"
       (string (slurp (string home "/.local/share/" (first kept) "/.prime-agent-install"))))
  (def c (rf/channel "1.2.0" releases))
  (defer (:close (c :server))
    (def r (install home c "--rollback"))
    (is= 0 (r :code))
    (is (string/find "Rolled back to prime-agent 1.1.0." (r :err)))
    (is= "1.1.0" (installed-version home))
    (is= 0 ((install home c "--rollback") :code))
    (is= "1.2.0" (installed-version home))
    (is= kept (generations home))))

(deftest an-install-stops-the-earlier-daemons-and-removes-the-typescript-npm-package
  # install-rust.sh's takeover: once the payload is published, the
  # TypeScript daemon on its default socket and a Rust build's on its pinned
  # one are stopped by their own shutdown requests, and the npm package is
  # uninstalled; npm unlinks the public command as it goes, and the
  # launcher is put back.
  (def home (rf/tmpdir "install-takeover"))
  (def uid (string/trim ((rf/run ["id" "-u"]) :out)))
  (def ts (fake-daemon/serve (string home "/prime-agent-" uid "/daemon.sock") "protocol-7-schema-29-a5c9d20f8b13"
                             :sessions [{:id "a"} {:id "b"}]))
  (def rust (fake-daemon/serve (string home "/prime-agent-rust-" uid "/daemon.sock") "protocol-7-schema-30-0000"
                               :build "pa-daemon-rs-0.10.4"))
  (def npm-prefix (string home "/npm"))
  (os/execute ["mkdir" "-p" (string npm-prefix "/lib/node_modules/prime-agent") (string home "/fakebin")] :p)
  (spit (string npm-prefix "/lib/node_modules/prime-agent/package.json")
        `{"name": "prime-agent", "version": "0.9.8", "engines": {"node": ">=20"}}`)
  (spit (string home "/fakebin/npm")
        (string "#!/bin/sh\n"
                "case \"$1 $2\" in\n"
                "  'root -g') echo " npm-prefix "/lib/node_modules ;;\n"
                "  'uninstall -g') echo \"$*\" >> " npm-prefix "/calls; rm -rf " npm-prefix "/lib/node_modules/$3; "
                "rm -f " home "/.local/bin/prime-agent ;;\n"
                "esac\n"))
  (os/chmod (string home "/fakebin/npm") 8r755)
  (def c (rf/channel "1.0.0" {"1.0.0" (rf/fake-archive home "1.0.0")}))
  (defer (do (:close (c :server)) ((ts :close)) ((rust :close)))
    (def r (install home c {"PATH" (string home "/fakebin:" (os/getenv "PATH"))
                            "PA_TEST_REAL_BUILD" (string (dyn *executable*) " " rf/root "/bin/prime-agent")}))
    (is= 0 (r :code))
    (is= @[@["list" "shutdown"] @["list" "shutdown"]]
         (map (fn [d] (map |($ "type") (d :requests))) [ts rust]))
    (is (string/find (string "Stopped the TypeScript daemon on " home "/prime-agent-" uid "/daemon.sock (2 sessions;") (r :err)))
    (is (string/find (string "Stopped the Rust daemon on " home "/prime-agent-rust-" uid "/daemon.sock (0 sessions;") (r :err)))
    (is= "uninstall -g prime-agent\n" (string (slurp (string npm-prefix "/calls"))))
    (is (string/find "Removed the TypeScript npm package prime-agent 0.9.8 (restore: npm install -g prime-agent@0.9.8)." (r :err)))
    (is= "1.0.0" (installed-version home))))

(deftest an-unrecognized-daemon-is-left-running-and-a-deferred-stop-probes-nothing
  # A daemon whose hello is no earlier product's is never commanded; with
  # PRIME_AGENT_DEFER_DAEMON_STOP the coordinator stops the daemons itself.
  (def home (rf/tmpdir "install-foreign"))
  (def uid (string/trim ((rf/run ["id" "-u"]) :out)))
  (def foreign (fake-daemon/serve (string home "/prime-agent-" uid "/daemon.sock") "someone-elses-schema"))
  (def c (rf/channel "1.0.0" {"1.0.0" (rf/fake-archive home "1.0.0")}))
  (defer (do (:close (c :server)) ((foreign :close)))
    (def build {"PA_TEST_REAL_BUILD" (string (dyn *executable*) " " rf/root "/bin/prime-agent")})
    (def deferred (install home c (merge build {"PRIME_AGENT_DEFER_DAEMON_STOP" "1"})))
    (def r (install home c build))
    (is= [0 0 @[]] [(deferred :code) (r :code) (foreign :requests)])
    (is (string/find "An unrecognized daemon (schema someone-elses-schema)" (r :err)))))

(deftest a-download-that-does-not-match-its-checksums-is-refused-and-nothing-changes
  (def home (rf/tmpdir "install-checksum"))
  (def good (rf/fake-archive home "1.0.0"))
  (def c (rf/channel "1.0.0" {"1.0.0" good}))
  (defer (:close (c :server))
    (is= 0 ((install home c) :code)))
  (def next-dir (rf/tmpdir "install-checksum-next"))
  (def tampered (rf/fake-archive next-dir "1.1.0"))
  # The manifest names one digest, SHA256SUMS another.
  (def c2 (rf/channel "1.1.0" {"1.1.0" tampered}
                      {"/releases/v1.1.0/SHA256SUMS"
                       (string (rf/sha256-hex good) "  prime-agent-1.1.0-" rf/plat ".tar.gz\n")}))
  (defer (:close (c2 :server))
    (def r (install home c2))
    (is= 1 (r :code))
    (is (string/find "the channel manifest and SHA256SUMS disagree" (r :err))))
  # SHA256SUMS agrees with the manifest but not with the bytes served.
  (def c3 (rf/channel "1.1.0" {"1.1.0" tampered}))
  (put (c3 :files) (string "/releases/v1.1.0/prime-agent-1.1.0-" rf/plat ".tar.gz") (slurp good))
  (defer (:close (c3 :server))
    (def r (install home c3))
    (is= 1 (r :code))
    (is (string/find "checksum mismatch" (r :err))))
  (is= "1.0.0" (installed-version home))
  (is= @[] (generations home)))

(deftest an-archive-whose-binary-reports-another-version-is-not-installed
  (def home (rf/tmpdir "install-pin"))
  (def c (rf/channel "1.0.0" {"1.0.0" (rf/fake-archive home "1.0.0" "0.9.0")}))
  (defer (:close (c :server))
    (def r (install home c))
    (is= 1 (r :code))
    (is (string/find "the archive is 1.0.0 but its binary reports 0.9.0" (r :err)))
    (is (nil? (os/stat (string home "/.local/share/prime-agent"))))))

(deftest the-pre-flight-knobs-answer-without-publishing
  (def home (rf/tmpdir "install-preflight"))
  (def releases @{"1.0.0" (rf/fake-archive home "1.0.0") "1.1.0" (rf/fake-archive home "1.1.0")
                  "2.0.0" (rf/fake-archive home "2.0.0" "1.9.0")})
  (each v ["1.0.0" "1.1.0"]
    (def c (rf/channel v releases))
    (defer (:close (c :server)) (assert (zero? ((install home c) :code)))))
  (def c (rf/channel "1.1.0" releases))
  (defer (:close (c :server))
    # The archive check validates and stops; a bad archive still fails it.
    (def ok (install home c {"PRIME_AGENT_ARCHIVE_CHECK" "1"} "--archive" (releases "1.0.0")))
    (def bad (install home c {"PRIME_AGENT_ARCHIVE_CHECK" "1"} "--archive" (releases "2.0.0")))
    (is= [0 1 "1.1.0"] [(ok :code) (bad :code) (installed-version home)])
    # The rollback check prints the generation a rollback would restore.
    (def r (install home c {"PRIME_AGENT_ROLLBACK_CHECK" "1"} "--rollback"))
    (is= [0 (string home "/.local/share/" (first (generations home)) "\n") "1.1.0"]
         [(r :code) (r :out) (installed-version home)])
    (is= @[] (filter |(string/has-prefix? ".prime-agent-stage" $) (os/dir (string home "/.local/share"))))))

(deftest a-local-archive-installs-and-an-unowned-payload-directory-is-refused
  (def home (rf/tmpdir "install-archive"))
  (def archive (rf/fake-archive home "2.0.0"))
  (def c (rf/channel "2.0.0" {"2.0.0" archive}))
  (defer (:close (c :server))
    (is= 0 ((install home c "--archive" archive) :code))
    (is= "2.0.0" (installed-version home))
    (def other (rf/tmpdir "install-unowned"))
    (os/mkdir (string other "/.local"))
    (os/mkdir (string other "/.local/share"))
    (os/mkdir (string other "/.local/share/prime-agent"))
    (spit (string other "/.local/share/prime-agent/notes.txt") "mine")
    (def r (install other c))
    (is= 1 (r :code))
    (is (string/find "is not an installer-owned payload" (r :err)))
    (is= "mine" (string (slurp (string other "/.local/share/prime-agent/notes.txt"))))))

(rf/remove-tmpdirs)
(report)
