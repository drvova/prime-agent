# The launch image: every module `src/main.janet` loads,
# compiled once and kept as one marshalled image, so a launch unmarshals
# them (about 0.04 s) instead of compiling about 300 modules from source
# (about 0.75 s of CPU in every process: the TUI, the daemon, each command).
#
# The image lives beside the sources, in `<root>/build/launch.jimage` (and
# the part a session's kernel thread loads, `kernel.jimage`), with its
# stamp in `<root>/build/launch.stamp`: the product version, the root,
# which launch it serves (the release binary's or a checkout's `janet
# bin/prime-agent`, whose modules differ in the release mark) and every
# source file's path, size and modification time. A launch
# (csrc/standalone.c's bootstrap, bin/prime-agent) loads the image only
# when the stamp file names the tree and the kind of launch it runs as, so
# an update, a moved install or an edited source is compiled from source
# again. The daemon makes the image, off its
# boot path, on a thread of its own that compiles the sources afresh, when the
# one beside it is missing or stale (`refresh`); a launch never waits on it,
# and an install directory it cannot write keeps launching from source.
#
# What a module computes as it loads is the image's: the paths it finds
# beside its own source (the image is made at the root it serves), the
# release-binary marks (the builder sets them as the binary does), and
# nothing of a process (no clock, randomness or environment is read at a
# module's top level).
#
# A checkout's launches use one too (made by its daemon as the release's
# is), which takes the compile off every launch the benchmarks time and the
# tests start; an edited source makes it stale until the next daemon.

(import ./version :as product)

(def root
  "The tree this module was loaded from: its `src/`'s parent."
  (let [f (dyn :current-file)
        abs (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))]
    (string/slice abs 0 (- (length abs) (length "/src/launch_image.janet")))))

(defn- paths [root]
  {:launch (string root "/build/launch.jimage") :kernel (string root "/build/kernel.jimage")
   :stamp (string root "/build/launch.stamp")})

(defn stamp
  ```What the image for the tree at `root` must have been made from: the
  version, the root, the kind of launch (the release mark this process
  carries) and each source file under `root`/src (path, size, modification
  time), in a stable order.```
  [root]
  (def out @"")
  (buffer/push out product/version "\n" root "\n"
               # Read from the root environment, where the binary binds it: a
               # thread's fibers (the image's maker, a kernel thread) do not
               # see it as a dynamic binding.
               (if (get root-env :prime-agent-standalone) "release" "checkout") "\n")
  (defn walk [dir]
    (each name (sort (os/dir dir))
      (def path (string dir "/" name))
      (def st (os/stat path))
      (case (get st :mode)
        :directory (walk path)
        :file (when (string/has-suffix? ".janet" name)
                (buffer/push out path " " (st :size) " " (st :modified) "\n"))
        nil)))
  (walk (string root "/src"))
  (string out))

(defn load
  ```Put the modules of the image beside `root` in `module/cache` when its
  stamp names this tree: the launch's `require`s then find them compiled.
  `part` :kernel takes only the modules a kernel thread loads (its own
  image, so a session's kernel holds no more than it compiles). Returns
  :loaded, or why it was not (:missing, :stale, :unreadable); the launch
  then compiles from source.```
  [root &opt part]
  (def p (paths root))
  (def kept (try (slurp (p :stamp)) ([_] nil)))
  (cond
    (nil? kept) :missing
    (not= (string kept) (stamp root)) :stale
    (let [[ok modules] (protect (unmarshal (slurp (p (or part :launch))) load-image-dict))]
      (if (and ok (table? modules))
        (do (merge-into module/cache modules) :loaded)
        :unreadable))))

(defn- build
  # Runs on its own thread (a VM of its own): compile `root`'s sources as
  # the launch of this kind (`release`: the binary's) loads them, marshal
  # every module they load, and write the image and then its stamp, each
  # through a temporary file renamed into place.
  [root release]
  # A new thread's module cache starts as a copy of the making process's
  # (the daemon's live modules): emptied, every module compiles afresh.
  (table/clear module/cache)
  # The binary binds its mark in the root environment every module loads under.
  (when release (put root-env :prime-agent-standalone true))
  (array/insert module/paths 0 [":all:.janet" :source |(string/has-prefix? "/" $)])
  (def before (stamp root))
  # A kernel thread's modules first (src/kernel/worker.janet): its layout
  # and every session's tool modules.
  (def worker (require (string root "/src/kernel/worker")))
  (each m [;(get-in worker ['layout-modules :value]) ;(get-in worker ['default-tool-modules :value])] (require m))
  (def kernel (table ;(kvs module/cache)))
  (require (string root "/src/main"))
  # Core's values are named by core's own image dictionaries, never by this
  # thread's root environment: it is a copy of the making process's, whose
  # bindings a launch lacks (a value equal to one of them would load as nil).
  (def launch (marshal (table ;(kvs module/cache)) make-image-dict))
  (def p (paths root))
  (def tag (string/join (map |(string/format "%02x" $) (os/cryptorand 4))))
  (each [path bytes] [[(p :launch) launch] [(p :kernel) (marshal kernel make-image-dict)] [(p :stamp) before]]
    (def tmp (string path ".tmp-" tag))
    (spit tmp bytes)
    (os/rename tmp path)))

(defn refresh
  ```Make the image beside `root` again when its stamp does not name this
  tree and this kind of launch: on a thread of its own, never awaited. Returns the thread's
  channel (it gives [:ok] or [:error reason] once the image is written or
  failed), or nil when the image is current.```
  [root]
  (def kept (try (slurp ((paths root) :stamp)) ([_] nil)))
  (unless (= (string kept) (stamp root))
    (def done (ev/thread-chan 1))
    (def release (truthy? (get root-env :prime-agent-standalone)))
    (ev/thread (fn []
                 (def [ok err] (protect (build root release)))
                 (ev/give done (if ok [:ok] [:error (string err)])))
               nil :n)
    done))
