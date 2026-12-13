# `prime-agent update`: the self-update of an installed release binary.
#
# It reads the release channel (<base>/latest.json), downloads this
# platform's archive from <base>/releases/v<version>/, checks it against the
# manifest row's SHA-256 and the release's SHA256SUMS, extracts it beside the
# installed payload, runs the new binary's `--version` (it must report the
# version it was published as), and swaps it in. The version it replaced is
# kept for `--rollback`.
#
# Two install layouts are in the field, and both are updated in place:
#   - the installer's (install.sh, install-rust.sh): the payload directory
#     <prefix>/share/prime-agent/ marked by .prime-agent-install, the
#     launcher <prefix>/bin/prime-agent. The new payload is exchanged with
#     the old in one rename (renameat2 RENAME_EXCHANGE, csrc/fs.c; two renames
#     where the file system cannot), and the old one becomes the recorded
#     rollback generation (share/prime-agent.old.<n>, listed in
#     share/.prime-agent-install-generations), under the installers' own
#     publication lock (share/.prime-agent-install.lock).
#   - the managed root a TypeScript-era updater activated
#     (docs/legacy-upgrade-contract.md): releases/<version>-<platform>-<sha256>/
#     with .archive-sha256 and .install-source, the launcher symlink
#     bin/prime-agent and bin/previous, and .activation-state. The launcher is
#     repointed by renaming a new symlink over it.
# A binary in neither layout (a checkout, a package manager's) is not this
# command's to replace.

(import ../std/http :as http)
(import ../std/json :as json)
(import ../std/natives :as natives)
(import ../kernel/processes :as processes)
(import ../lease :as lease)
(import ./registry :as registry)
(import ./report :as report)
(import ../runtime/daemon :as daemon)
(import ../runtime/keeper :as keeper)

(def default-base-url
  "The official download base (install.sh's DOWNLOAD_BASE_URL_DEFAULT)."
  "https://pub-728493de92a943e2a9b2d17b4719f318.r2.dev")

(def- marker-head
  # The payload marker's first words, as every installer in the field writes them.
  "install-rust.sh channel")

(def- managed-marker "prime-agent-native-v1")

(def- not-owned
  "This compiled application is not owned by the Prime Agent installer. Update it using its original installer.")

(defn- native-fn [module name]
  (get-in (native (string (natives/native-dir) "/" module ".so")) [(symbol name) :value]))

(defn platform
  ```This machine's release platform alias (linux-x64, linux-arm64, and
  their -musl builds where the system's loader is musl's), or nil.```
  []
  (when (= (os/which) :linux)
    (when-let [arch (case (os/arch) :x64 "x64" :aarch64 "arm64" :arm64 "arm64")]
      (def musl (find |(string/has-prefix? "ld-musl-" $) (or (try (os/dir "/lib") ([_] nil)) [])))
      (string "linux-" arch (if musl "-musl" "")))))

# ------------------------------------------------------------------
# Versions (pa-core update/version.rs): semver with prerelease order

(def- digits '(* (some (range "09")) -1))

(defn- parse-version [v]
  (def t (string/triml (string/trim v) "v"))
  (def core (first (string/split "+" t)))
  (def dash (string/find "-" core))
  (def nums (string/split "." (if dash (string/slice core 0 dash) core)))
  (when (and (= 3 (length nums)) (all |(peg/match digits $) nums))
    {:nums (tuple ;(map scan-number nums)) :pre (when dash (string/slice core (inc dash)))}))

(defn- compare-pre [a b]
  (def as (string/split "." a))
  (def bs (string/split "." b))
  (var r 0)
  (for i 0 (max (length as) (length bs))
    (def x (get as i))
    (def y (get bs i))
    (set r (cond
             (nil? x) -1
             (nil? y) 1
             (= x y) 0
             (and (peg/match digits x) (peg/match digits y)) (cmp (scan-number x) (scan-number y))
             (peg/match digits x) -1
             (peg/match digits y) 1
             (cmp x y)))
    (unless (zero? r) (break)))
  r)

(defn newer?
  ```Whether version `candidate` is newer than `current` (semver; a release
  is newer than its prereleases). Versions that do not parse are newer when
  they differ.```
  [candidate current]
  (def a (parse-version candidate))
  (def b (parse-version current))
  (if (and a b)
    (let [base (cmp (a :nums) (b :nums))]
      (pos? (if (not= 0 base)
              base
              (cond
                (and (nil? (a :pre)) (nil? (b :pre))) 0
                (nil? (a :pre)) 1
                (nil? (b :pre)) -1
                (compare-pre (a :pre) (b :pre))))))
    (not= (string/trim candidate) (string/trim current))))

(defn update-candidate?
  ```Whether the channel's `candidate` should replace `current` (pa-core
  update/version.rs `is_release_update_candidate`): newer, and never only
  through an opaque build tag at the same base version (`0.10.0-rust-64f66e3d`
  over `0.10.0-rust-4a8bcb15`: a git sha is not build recency), which needs
  the deciding prerelease identifiers both numeric.```
  [candidate current]
  (def a (parse-version candidate))
  (def b (parse-version current))
  (def opaque
    (when (and a b (= (a :nums) (b :nums)) (a :pre) (b :pre))
      (def as (string/split "." (a :pre)))
      (def bs (string/split "." (b :pre)))
      (var verdict false)
      (for i 0 (max (length as) (length bs))
        (def x (get as i))
        (def y (get bs i))
        (cond
          (= x y) nil
          # A prefix extension is not a recency claim either.
          (or (nil? x) (nil? y)) (do (set verdict true) (break))
          (do (set verdict (not (and (peg/match digits x) (peg/match digits y)))) (break))))
      verdict))
  (and (not opaque) (newer? candidate current)))

# ------------------------------------------------------------------
# The channel

(defn- get-url
  "GET `url`, following up to five redirects; the body, or an error naming the URL."
  [url env]
  (var target url)
  (var result nil)
  (for _ 0 6
    (def res (http/request "GET" target {:proxy (http/proxy-for env (http/parse-url target)) :timeout 600
                                         :headers {"User-Agent" (string "prime-agent/" registry/version)}}))
    (def location (get-in res [:headers "location"]))
    (cond
      (and (index-of (res :status) [301 302 303 307 308]) location)
      (set target (if (string/has-prefix? "/" location)
                    (let [u (http/parse-url target)]
                      (string (u :scheme) "://" (u :host) ":" (u :port) location))
                    location))
      (= 200 (res :status)) (do (set result (res :body)) (break))
      (errorf "%s answered %d" target (res :status))))
  (or result (errorf "%s redirected too many times" url)))

(defn- base-urls [env]
  (def base (string/trimr (or (get env "PRIME_AGENT_DOWNLOAD_BASE_URL") default-base-url) "/"))
  (def assets (string/trimr (or (get env "PRIME_AGENT_RELEASE_ASSETS_URL") (string base "/releases")) "/"))
  (each u [base assets]
    (unless (or (string/has-prefix? "https://" u)
                (and (string/has-prefix? "http://" u) (= "1" (get env "PRIME_AGENT_ALLOW_HTTP"))))
      (errorf "the download URL must be https: %s" u)))
  [base assets])

(defn latest-release
  ```The channel's current release: {:version :rows}, where each row
  {:platform :file :sha256} names exactly prime-agent-<version>-<platform>.tar.gz
  with a 64-digit digest (rows that do not are dropped, as the Rust reader
  drops them). `binariesV2` (or `binaries_v2`) wins over `binaries`.```
  [base env]
  (def m (json/decode (get-url (string base "/latest.json") env) :string))
  (unless (and (dictionary? m) (string? (get m "version")))
    (errorf "%s/latest.json is not a release manifest" base))
  (def version (string/triml (get m "version") "v"))
  (def rows (or (get m "binariesV2") (get m "binaries_v2") (get m "binaries") []))
  {:version version
   :rows (filter (fn [r]
                   (and (dictionary? r)
                        (= (get r "file") (string "prime-agent-" version "-" (get r "platform") ".tar.gz"))
                        (peg/match '(* (32 (set "0123456789abcdef")) (32 (set "0123456789abcdef")) -1)
                                   (or (get r "sha256") ""))))
                 rows)})

# ------------------------------------------------------------------
# Installations

(defn- real [p] (os/realpath p))
(defn- parent [p] (string/slice p 0 (or (last (string/find-all "/" p)) 0)))
(defn- base-name [p] (string/slice p (inc (or (last (string/find-all "/" p)) -1))))
(defn- file? [p] (= :file (os/stat p :mode)))
(defn- dir? [p] (= :directory (os/stat p :mode)))

(defn installation
  ```The install layout `executable` runs from: {:kind :installer :prefix :share}
  or {:kind :managed :root :release-dir}, or nil when it is neither.```
  [executable]
  (def exe (real executable))
  (def dir (parent exe))
  (def above (parent dir))
  (cond
    (and (= "prime-agent" (base-name dir)) (= "share" (base-name above))
         (file? (string dir "/.prime-agent-install")))
    {:kind :installer :prefix (parent above) :share dir}
    (and (= "releases" (base-name above))
         (= managed-marker (string/trim (or (try (slurp (string (parent above) "/.managed")) ([_] nil)) ""))))
    {:kind :managed :root (parent above) :release-dir dir}))

(defn- marker-version [dir]
  (def m (try (string (slurp (string dir "/.prime-agent-install"))) ([_] "")))
  (when (string/has-prefix? (string marker-head " ") m)
    (get (peg/match '(* (thru "\nversion ") (<- (some (if-not (set "\r\n") 1)))) m) 0)))

(defn- run-probe
  "Run `exe --version` (bounded); its trimmed output, or nil."
  [exe]
  (def p (os/spawn ["timeout" "30" exe "--version"] :p {:out :pipe :err :pipe}))
  (def out (string (ev/read (p :out) :all)))
  (ev/read (p :err) :all)
  (def code (os/proc-wait p))
  (os/proc-close p)
  (when (zero? code) (string/trim out)))

(defn- stage-archive
  ```Extract `archive` into a new directory under `into` and check it: an
  executable prime-agent whose --version is `version`. Returns the directory.```
  [archive into version]
  (def stage (string into "/.prime-agent-stage." (string/join (map |(string/format "%02x" $) (os/cryptorand 6)))))
  (os/mkdir stage)
  (def ok
    (try
      (do
        (unless (zero? (os/execute ["tar" "-xzf" archive "-C" stage] :p))
          (errorf "could not extract %s" archive))
        (unless (and (file? (string stage "/prime-agent"))
                     (not= 0 (band (os/stat (string stage "/prime-agent") :int-permissions) 8r111)))
          (errorf "%s holds no executable prime-agent" archive))
        (def reported (run-probe (string stage "/prime-agent")))
        (unless (= reported version)
          (errorf "the archive is %s but its binary reports %s; it was not installed" version (or reported "nothing")))
        true)
      ([err] (os/execute ["rm" "-rf" stage] :p) (error err))))
  (when ok stage))

(defn- with-lock
  "Run `f` holding the installers' publication lock under `prefix`/share."
  [prefix f]
  (def lock (string prefix "/share/.prime-agent-install.lock"))
  (unless (try (do (os/symlink (string (lease/own-pid)) lock) true) ([_] false))
    (def holder (scan-number (or (try (os/readlink lock) ([_] nil)) "")))
    (if (and holder (processes/running? holder))
      (errorf "another installer (pid %d) is publishing to %s; retry when it finishes" holder prefix)
      (errorf "a previous installer left a stale lock; remove it and retry: rm -f %s" lock)))
  (defer (os/rm lock) (f)))

(defn- fresh-slot [base]
  (var n 1)
  (var slot (string base "." (lease/own-pid)))
  (while (os/stat slot) (++ n) (set slot (string base "." (lease/own-pid) "." n)))
  slot)

(defn- exchange
  "Swap directories `a` and `b`: in one step where the file system can."
  [a b]
  (unless ((native-fn "fs" "exchange") a b)
    (def parked (fresh-slot (string b ".swap")))
    (os/rename b parked)
    (os/rename a b)
    (os/rename parked a)))

(defn- record-path [prefix] (string prefix "/share/.prime-agent-install-generations"))

(defn- recorded-generations [prefix]
  (def text (try (string (slurp (record-path prefix))) ([_] "")))
  (filter |(string/has-prefix? (string prefix "/share/prime-agent.old.") $)
          (string/split "\n" text)))

(defn- publish-installer
  ```Publish the checked `stage` as the installer layout's payload: sweep the
  earlier generations, exchange, and keep the replaced payload as the new
  recorded generation. Returns the replaced version's executable.```
  [inst stage version]
  (spit (string stage "/.prime-agent-install") (string marker-head " stable\nversion " version "\n"))
  (with-lock (inst :prefix)
    (fn []
      (each g (recorded-generations (inst :prefix))
        (when (file? (string g "/.prime-agent-install"))
          (os/execute ["rm" "-rf" g] :p)))
      (exchange stage (inst :share))
      (def kept (fresh-slot (string (inst :prefix) "/share/prime-agent.old")))
      (os/rename stage kept)
      (spit (record-path (inst :prefix)) (string kept "\n") :a)
      (string kept "/prime-agent"))))

(defn- rollback-installer
  ```Exchange the newest recorded generation with the payload. Returns
  [version replaced-executable]: the replaced payload takes the generation's
  recorded place, so a second rollback undoes the first.```
  [inst]
  (def from (last (filter |(and (file? (string $ "/prime-agent")) (marker-version $))
                          (recorded-generations (inst :prefix)))))
  (unless from
    (errorf "nothing to roll back: no previous version is kept under %s/share" (inst :prefix)))
  (def version (marker-version from))
  (with-lock (inst :prefix) (fn [] (exchange from (inst :share))))
  [version (string from "/prime-agent")])

(defn- link-target [name] (string "../releases/" name "/prime-agent"))

(defn- repoint
  "Point the managed root's bin/`link` at `target` by renaming a new symlink over it."
  [root link target]
  (def tmp (string root "/bin/." link ".new." (lease/own-pid)))
  (when (os/lstat tmp) (os/rm tmp))
  (os/symlink target tmp)
  (os/rename tmp (string root "/bin/" link)))

(defn- publish-managed
  ```Publish the checked `stage` as releases/<version>-<platform>-<sha256>/ and
  activate it: .activation-state first (the current and previous targets),
  then bin/previous and bin/prime-agent. Returns the replaced version's
  executable. A release directory of that name already there (the running
  release, on a forced reinstall) is never replaced: the new one takes the
  next free .<n> suffix the layout allows.```
  [inst stage version plat sha source]
  (def base (string version "-" plat "-" sha))
  (var name base)
  (var n 0)
  (while (os/lstat (string (inst :root) "/releases/" name))
    (++ n)
    (set name (string base "." n)))
  (def dir (string (inst :root) "/releases/" name))
  (spit (string stage "/.archive-sha256") (string sha "\n"))
  (spit (string stage "/.install-source") (string source "\n"))
  (os/rename stage dir)
  (def current (os/readlink (string (inst :root) "/bin/prime-agent")))
  (spit (string (inst :root) "/.activation-state") (string (link-target name) "\n" current "\n"))
  (repoint (inst :root) "previous" current)
  (repoint (inst :root) "prime-agent" (link-target name))
  (string (inst :root) "/bin/" current))

(defn- rollback-managed
  "Swap the managed root's launcher with the previous release's. Returns [version replaced-executable]."
  [inst]
  (def root (inst :root))
  (def state (try (string (slurp (string root "/.activation-state"))) ([_] nil)))
  (def previous (if state (get (string/split "\n" state) 1) (try (os/readlink (string root "/bin/previous")) ([_] nil))))
  (def m (when previous (peg/match '(* "../releases/" (<- (some (if-not "/" 1))) "/prime-agent" -1) previous)))
  (unless (and m (file? (string root "/releases/" (m 0) "/prime-agent")))
    (errorf "nothing to roll back: %s records no previous release" root))
  (def current (os/readlink (string root "/bin/prime-agent")))
  (spit (string root "/.activation-state") (string previous "\n" current "\n"))
  (repoint root "previous" current)
  (repoint root "prime-agent" previous)
  [(get (peg/match ~(* (<- (to ,(string "-" (platform) "-")))) (m 0)) 0) (string root "/bin/" current)])

(def interactive-env
  ```Set on the update a window's /update runs (src/tui/update_command.janet):
  an update with nothing to install then exits 75, "not attempted".```
  "PRIME_AGENT_INTERACTIVE_SELF_UPDATE")

(defn- restart-daemon
  ```Restart agent dir `dir`'s daemon onto the new build: its stop is
  announced as an update's restart (system/closing {:reason "update"}), so
  its windows wait for the successor and reattach
  (src/tui/reconnect.janet), and the successor is started from `launcher`
  (the path this update replaced the build behind) as a kept launch, at
  the same `endpoint` (--daemon-socket or PRIME_AGENT_DAEMON_SOCKET, which
  install-rust.sh's launcher sets; daemon/endpoint-files). False when no
  daemon answers there.```
  [dir launcher env endpoint]
  (when-let [c (try (daemon/connect dir endpoint) ([_] nil))]
    (defer ((c :close))
      ((c :call) "daemon.shutdown" {:reason "update" :estSeconds 10}))
    (def deadline (+ (os/clock :monotonic) 30))
    (def port-file (first (daemon/endpoint-files dir endpoint)))
    (while (and (os/stat port-file) (< (os/clock :monotonic) deadline))
      (ev/sleep 0.05))
    (os/spawn [launcher "--mode" "daemon" "--agent-dir" dir ;(if endpoint ["--daemon-socket" endpoint] [])] :pde
              (merge env {keeper/keeper-env "1"}))
    (print "Restarted the background service on the new build; open windows reattach to it.")
    true))

(defn- stop-daemon
  "Ask the replaced version's daemon to stop, with that version's own command."
  [exe]
  (if (and exe (file? exe)
           (zero? (os/execute ["timeout" "60" exe "shutdown" "--force"] :p {:out (os/open "/dev/null" :w)
                                                                         :err (os/open "/dev/null" :w)})))
    (print "Stopped the previous version's background service (if one was running).")
    (eprint "The previous version's background service did not answer a shutdown request; if one runs, stop it: prime-agent shutdown --force")))

# ------------------------------------------------------------------
# The command

(defn- parse-options [args]
  (var o @{})
  (var i 0)
  (while (< i (length args))
    (def a (args i))
    (case a
      "--check" (put o :check true)
      "--force" (put o :force true)
      "--rollback" (put o :rollback true)
      "--archive" (do (put o :archive (or (get args (inc i)) (error "--archive needs the path of a release archive")))
                      (++ i))
      # The install source a managed root's release records (an http(s) URL).
      "--source" (do (put o :source (or (get args (inc i)) (error "Missing value for --source.")))
                     (++ i))
      (errorf "Unknown option for update: %s" a))
    (++ i))
  (when (and (o :rollback) (o :archive)) (error "--rollback and --archive are exclusive"))
  (when (and (o :source) (not (o :archive))) (error "--source is only valid with --archive."))
  (when (and (o :source) (not (peg/match '(* (+ "https://" "http://") 1) (o :source))))
    (error "--source must be an http(s) URL."))
  (when (and (o :check) (or (o :rollback) (o :archive) (o :force))) (error "--check takes no other option"))
  o)

(defn- check [env]
  (def [base] (base-urls env))
  (def latest (latest-release base env))
  (def plat (platform))
  (print "Platform: " plat)
  (print "Running:  " registry/version)
  (print "Latest:   " (latest :version) " (" base "/latest.json)")
  (print (cond
           (not (update-candidate? (latest :version) registry/version)) "Up to date."
           (not (find |(= plat ($ "platform")) (latest :rows)))
           (string (latest :version) " is the latest release, but no build of it is published for " plat ".")
           "An update is available — run `prime-agent update` to install it."))
  0)

(defn- install-version
  "Download, check and publish `version`'s archive for this platform."
  [inst env version manifest-sha]
  (def [base assets] (base-urls env))
  (def plat (platform))
  (def file (string "prime-agent-" version "-" plat ".tar.gz"))
  (def sums (string (get-url (string assets "/v" version "/SHA256SUMS") env)))
  (def sums-sha (get (peg/match ~(* (thru (* (<- (64 (set "0123456789abcdef"))) "  " ,file (+ "\n" -1)))) sums) 0))
  (unless sums-sha (errorf "SHA256SUMS of %s has no line for %s" version file))
  (unless (= sums-sha manifest-sha)
    (errorf "the channel manifest and SHA256SUMS disagree about %s; the installed version was kept" file))
  (print "Downloading " file)
  (def body (get-url (string assets "/v" version "/" file) env))
  (def sha (string/join (map |(string/format "%02x" $) ((native-fn "tls" "sha256") body))))
  (unless (= sha manifest-sha)
    (errorf "checksum mismatch for %s: the download is corrupt; the installed version was kept" file))
  (def into (if (= :installer (inst :kind)) (string (inst :prefix) "/share") (string (inst :root) "/releases")))
  (def archive (string into "/.prime-agent-download." (lease/own-pid) ".tar.gz"))
  (spit archive body)
  (def stage (defer (os/rm archive) (stage-archive archive into version)))
  (if (= :installer (inst :kind))
    (publish-installer inst stage version)
    (publish-managed inst stage version plat sha base)))

(defn run
  ```Run `prime-agent update` with `args`. `executable` is the release binary
  this process runs from (nil for a checkout); `env` the launch environment;
  `agent-dir` the agent dir whose daemon a new build restarts, at `endpoint`
  (nil: the default; the replaced version's own `shutdown --force` stops it
  when none answers there). Returns the exit code.```
  [args &named env executable agent-dir endpoint]
  (def [ok opts] (protect (parse-options args)))
  (unless ok (break (report/fail opts "Run \"prime-agent help update\" for usage.")))
  (def inst (when executable (installation executable)))
  (defn switch-daemon [replaced]
    (unless (and agent-dir (restart-daemon agent-dir executable (or env {}) endpoint))
      (stop-daemon replaced)))
  (def [done code]
    (protect
      (cond
        (opts :check) (check env)
        (nil? inst) (report/fail not-owned)
        (nil? (platform)) (report/fail (string "no release is published for " (os/which) " " (os/arch)))
        # The installer's own flags: a managed root takes --source, an
        # installer install keeps its channel.
        (and (= :installer (inst :kind)) (opts :source))
        (report/fail "--source only applies to managed installs."
                     "An installer install keeps updating from its release channel.")
        (and (= :managed (inst :kind)) (opts :archive) (not (opts :source)))
        (report/fail "--archive needs --source <https-url>."
                     "The install source is recorded in the release and future updates resolve from it.")
        # The installer's own forced daemon stop is a different flag the
        # update never forwards: refused rather than dropped.
        (and (= :installer (inst :kind)) (or (opts :archive) (opts :rollback)) (opts :force))
        (report/fail "--force does not apply to --rollback or --archive."
                     "To stop busy daemons first, run \"prime-agent shutdown --force\" and re-run.")
        (opts :rollback)
        (let [[version replaced] (if (= :installer (inst :kind)) (rollback-installer inst) (rollback-managed inst))]
          (print "Rolled back to " version " — restart prime-agent to run it")
          (switch-daemon replaced)
          0)
        (opts :archive)
        (let [path (opts :archive)
              name (base-name path)
              m (peg/match ~(* "prime-agent-" (<- (to ,(string "-" (platform) ".tar.gz"))) ,(string "-" (platform) ".tar.gz") -1) name)]
          (unless m (errorf "%s is not a %s release archive (prime-agent-<version>-%s.tar.gz)" name (platform) (platform)))
          (def version (string/triml (m 0) "v"))
          (def replaced
            (if (= :installer (inst :kind))
              (publish-installer inst (stage-archive (real path) (string (inst :prefix) "/share") version) version)
              # A managed root: the release named by the archive's own digest,
              # recording --source as where future updates resolve from.
              (let [sha (string/join (map |(string/format "%02x" $) ((native-fn "tls" "sha256") (slurp path))))]
                (publish-managed inst (stage-archive (real path) (string (inst :root) "/releases") version)
                                 version (platform) sha (opts :source)))))
          (print "Installed " version " — restart prime-agent to run it")
          (switch-daemon replaced)
          0)
        (let [[base] (base-urls env)
              latest (latest-release base env)
              row (find |(= (platform) ($ "platform")) (latest :rows))]
          (cond
            (and (not (opts :force)) (not (update-candidate? (latest :version) registry/version)))
            (do (print "Already up to date (" registry/version ").")
              (if (= "1" (get env interactive-env)) 75 0))
            (nil? row)
            (report/fail (string (latest :version) " is the latest release, but no build of it is published for " (platform) "."))
            (let [replaced (install-version inst env (latest :version) (row "sha256"))]
              (print "Updated to " (latest :version) " — restart prime-agent to run the new build")
              (switch-daemon replaced)
              0))))))
  (if done code (report/fail code)))
