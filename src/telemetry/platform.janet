# The platform properties every telemetry event carries (`pa-telemetry`
# `platform`): the product version, the schema version and revision, the
# build channel, the workload origin, and what the machine is (OS family,
# architecture, libc and its version, CPU baseline, kernel release). Detection reads /proc
# once per process, from the delivery worker, never from a caller's path.

(import ./catalog :as catalog)
(import ../cli/registry :as registry)

(def version
  ```The product version stamped on every event, on the analytics request's
  user agent and on the daemon's welcome: the release version `--version`
  prints (src/cli/registry.janet, which the release archive is named after),
  so `status` and a reconnected window name the version the installer put in
  place.```
  registry/version)

(def schema-revision "The schema's revision within its version." 3)

(def release-build
  ```Whether this process is the release binary: csrc/standalone.c binds
  :prime-agent-standalone in the root environment every module loads under
  (Rust's release profile); the sources run by `janet` from a checkout are a
  development build (Rust's debug build).```
  (truthy? (dyn :prime-agent-standalone)))

(def build-channel
  ```The build channel (pa-telemetry `build_channel`): a development build is
  `development`; a release whose version carries a `beta` prerelease is
  `prerelease`; every other release `release`.```
  (cond (not release-build) "development"
        (and (string/find "-" version) (string/find "beta" version)) "prerelease"
        "release"))

(defn- read-prefix [path n]
  (def f (try (file/open path :rb) ([_] nil)))
  (when f (defer (file/close f) (string (or (file/read f n) "")))))

(defn- sanitize-version
  "A version text kept to the characters a version has, at most 64 bytes; unknown when empty."
  [text]
  (def kept (string/join (peg/match ~(any (+ (<- (some (+ (range "az" "AZ" "09") (set "._+-")))) 1)) (or text ""))))
  (if (empty? kept) "unknown" (catalog/cap-string kept 64)))

(defn glibc-banner-version
  ```The glibc version in `library`'s bytes (its banner `... stable release
  version 2.39.`), or nil without one.```
  [library]
  (when-let [i (string/find "release version " library)]
    (def start (+ i (length "release version ")))
    (def digits (first (peg/match ~(<- (any (+ (range "09") "."))) (string/slice library start (min (length library) (+ start 16))))))
    (def v (string/trimr digits "."))
    (unless (empty? v) v)))

(defn- loaded-glibc-version
  "The running glibc's version: the banner of the libc.so.6 that /proc/self/maps shows loaded."
  [maps]
  (def path (find |(string/has-suffix? "/libc.so.6" $)
                  (map |(last (string/split " " $)) (string/split "\n" maps))))
  (when path
    (when-let [library (try (slurp path) ([_] nil))]
      (glibc-banner-version library))))

(defn- detect []
  (def os (os/which))
  (def linux (= os :linux))
  (def maps (when linux (read-prefix "/proc/self/maps" 1048576)))
  (def cpuinfo (when (and linux (= (os/arch) :x64)) (read-prefix "/proc/cpuinfo" 16384)))
  {:libc (cond (not linux) "none"
               (and maps (string/find "ld-musl" maps)) "musl"
               "glibc")
   :libc-version (or (when (and maps (not (string/find "ld-musl" maps))) (loaded-glibc-version maps)) "unknown")
   :cpu-baseline (cond (not= (os/arch) :x64) "not_applicable"
                       (nil? cpuinfo) "unknown"
                       (let [line (find |(string/has-prefix? "flags" $) (string/split "\n" cpuinfo))]
                         (cond (nil? line) "unknown"
                               (index-of "avx2" (string/split " " (string/trim (last (string/split ":" line))))) "avx2"
                               "no_avx2")))
   :os-release (sanitize-version (when linux (read-prefix "/proc/sys/kernel/osrelease" 256)))})

(var- fidelity "The machine's detected properties, once per process." nil)

(defn- os-family []
  (case (os/which) :windows "win32" :macos "darwin" (string (os/which))))

(defn- architecture []
  (case (os/arch) :x64 "x64" :aarch64 "arm64" :x86 "ia32" :ppc64 "ppc64" (string (os/arch))))

(defn base-properties
  ```The properties every event carries for `execution-mode` ("interactive",
  "daemon", "print", ...), with the workload origin from the launch
  environment `env` (PRIME_AGENT_TELEMETRY_ORIGIN "internal" or "test").```
  [execution-mode env]
  (unless fidelity (set fidelity (detect)))
  (def origin (string/trim (get env "PRIME_AGENT_TELEMETRY_ORIGIN" "")))
  {"version" version
   "schema_version" catalog/schema-version
   "schema_revision" schema-revision
   "build_channel" build-channel
   "workload_origin" (cond (index-of origin ["internal" "test"]) origin
                           (= execution-mode "interactive") "interactive"
                           "automated")
   "os_family" (os-family)
   "architecture" (architecture)
   "install_method" "source"
   "execution_mode" execution-mode
   "libc" (fidelity :libc)
   "libc_version" (fidelity :libc-version)
   "cpu_baseline" (fidelity :cpu-baseline)
   "os_release" (fidelity :os-release)
   "os_product_version" "unknown"})
