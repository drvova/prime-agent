# The release binary's launch image: every module `src/main.janet` loads,
# compiled once and kept as one marshalled image, so a launch unmarshals
# them (about 0.04 s) instead of compiling about 300 modules from source
# (about 0.75 s of CPU in every process: the TUI, the daemon, each command).
#
# The image lives beside the binary, in `<root>/build/launch.jimage`, with
# its stamp in `<root>/build/launch.stamp`: the product version, the install
# root and every source file's path, size and modification time. A launch
# (csrc/standalone.c's bootstrap) loads the image only when the stamp file
# names the tree it runs from, so an update, a moved install or an edited
# source is compiled from source again. The daemon makes the image, off its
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
# Only the release binary uses the image; a checkout run by `janet` always
# compiles its sources.

(import ./version :as product)

(defn- paths [root]
  {:image (string root "/build/launch.jimage") :stamp (string root "/build/launch.stamp")})

(defn stamp
  ```What the image for the tree at `root` must have been made from: the
  version, the root and each source file under `root`/src (path, size,
  modification time), in a stable order.```
  [root]
  (def out @"")
  (buffer/push out product/version "\n" root "\n")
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
  Returns :loaded, or why it was not (:missing, :stale, :unreadable); the
  launch then compiles from source.```
  [root]
  (def p (paths root))
  (def kept (try (slurp (p :stamp)) ([_] nil)))
  (cond
    (nil? kept) :missing
    (not= (string kept) (stamp root)) :stale
    (let [[ok modules] (protect (unmarshal (slurp (p :image)) (env-lookup root-env)))]
      (if (and ok (table? modules))
        (do (merge-into module/cache modules) :loaded)
        :unreadable))))

(defn- build
  # Runs on its own thread (a VM of its own): compile `root`'s sources as
  # the binary loads them, marshal every module they load, and write the
  # image and then its stamp, each through a temporary file renamed into
  # place.
  [root]
  # The binary binds its mark in the root environment every module loads under.
  (put root-env :prime-agent-standalone true)
  (array/insert module/paths 0 [":all:.janet" :source |(string/has-prefix? "/" $)])
  (def before (stamp root))
  (require (string root "/src/main"))
  (def image (marshal (table ;(kvs module/cache)) (invert (env-lookup root-env))))
  (def p (paths root))
  (def tag (string/join (map |(string/format "%02x" $) (os/cryptorand 4))))
  (each [path bytes] [[(p :image) image] [(p :stamp) before]]
    (def tmp (string path ".tmp-" tag))
    (spit tmp bytes)
    (os/rename tmp path)))

(defn refresh
  ```Make the image beside `root` again when its stamp does not name this
  tree: on a thread of its own, never awaited. Returns the thread's
  channel (it gives [:ok] or [:error reason] once the image is written or
  failed), or nil when the image is current.```
  [root]
  (def kept (try (slurp ((paths root) :stamp)) ([_] nil)))
  (unless (= (string kept) (stamp root))
    (def done (ev/thread-chan 1))
    (ev/thread (fn []
                 (def [ok err] (protect (build root)))
                 (ev/give done (if ok [:ok] [:error (string err)])))
               nil :n)
    done))
