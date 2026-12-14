# The launch image (src/launch_image.janet): made on a thread for the tree
# it serves, loaded by a launch only while its stamp names that tree and
# that kind of launch, and holding the modules as that launch loads them.
(use ./harness)
(import ../src/launch_image :as launch-image)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-launch-image-" (os/time) "-" (math/floor (* 1000 (os/clock)))))
(def src (let [f (dyn :current-file)
               abs (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))]
           (string (string/slice abs 0 (- (length abs) (length "/test/test-launch-image.janet"))) "/src")))

(defn- launch
  # What a launch from `root` sees once it loaded the image: the load's
  # outcome, whether `require` answered main from it, and the release mark a
  # module took as it loaded. A `release` launch carries the binary's mark.
  [root &opt release]
  # The bootstrap of csrc/standalone.c (and bin/prime-agent), run by a plain `janet`.
  (def code (string/format
              ```(when %j (put root-env :prime-agent-standalone true))
              (array/insert module/paths 0 [":all:.janet" :source |(string/has-prefix? "/" $)])
              (def li (require %j))
              (def loaded ((get-in li ['load :value]) %j))
              (def cached (module/cache %j))
              (def main (require %j))
              (def platform (module/cache %j))
              (prin (string/format "%%j" [loaded (and cached (= cached main) true)
                                         (get-in platform ['release-build :value])
                                         (get-in (module/cache %j) ['root :value])
                                         (truthy? (module/cache "/made-for/live.janet"))]))```
              release (string root "/src/launch_image") root (string root "/src/main.janet")
              (string root "/src/main") (string root "/src/telemetry/platform.janet")
              (string root "/src/launch_image.janet")))
  (def p (os/spawn ["janet" "-e" code] :p {:out :pipe}))
  (def out (:read (p :out) :all))
  (os/proc-wait p)
  (parse (string out)))

(deftest an-image-made-for-a-tree-serves-its-launches-until-the-tree-changes
  (os/mkdir tmp)
  (defer (os/execute ["rm" "-rf" tmp] :p)
    (os/mkdir (string tmp "/build"))
    (os/symlink src (string tmp "/src"))
    (def before (launch tmp))
    # A binding of the making process's root environment holding a value a
    # module holds too (here the tree's root) is not how the image names
    # that value: a launch has no such binding.
    (put root-env 'made-for @{:value tmp})
    # Nor are the modules it has loaded (the daemon's, live) the image's:
    # the image's are compiled afresh.
    (put module/cache "/made-for/live.janet" @{})
    (def made (ev/take (launch-image/refresh tmp)))
    (def again (launch-image/refresh tmp))
    (def after (launch tmp))
    # A kernel thread's part holds its worker and tool modules, not the program's.
    (def kernel-part
      (let [code (string/format
                   ```(array/insert module/paths 0 [":all:.janet" :source |(string/has-prefix? "/" $)])
                   (def li (require %j))
                   (def loaded ((get-in li ['load :value]) %j :kernel))
                   (prin (string/format "%%j" [loaded (truthy? (module/cache %j)) (truthy? (module/cache %j))]))```
                   (string tmp "/src/launch_image") tmp (string tmp "/src/tools.janet") (string tmp "/src/main.janet"))
            p (os/spawn ["janet" "-e" code] :p {:out :pipe})
            out (:read (p :out) :all)]
        (os/proc-wait p)
        (parse (string out))))
    # This process is a checkout's: the release binary's launch, whose
    # modules carry its mark, does not take that image.
    (def release (launch tmp true))
    # A stamp that names another tree (an update, an edited source) is stale.
    (spit (string tmp "/build/launch.stamp") "0.0.0\n")
    (is= [[:missing nil false tmp false] [:ok] nil [:loaded true false tmp false] [:stale nil true tmp false]
          [:stale nil false tmp false]]
         [before made again after release (launch tmp)])
    (is= [:loaded true false] kernel-part)))

(deftest a-release-image-serves-the-release-launch-and-its-kernel-threads
  # A thread's fibers do not see the release mark as a dynamic binding,
  # only in the root environment: the image's maker (a thread) and a
  # release kernel thread (src/kernel/worker.janet's thread-main) must still
  # read the stamp as the release's, or the launch never takes the image.
  (def root (string tmp "-release"))
  (os/mkdir root)
  (defer (os/execute ["rm" "-rf" root] :p)
    (os/mkdir (string root "/build"))
    (os/symlink src (string root "/src"))
    (def code (string/format
                ```(put root-env :prime-agent-standalone true)
                (array/insert module/paths 0 [":all:.janet" :source |(string/has-prefix? "/" $)])
                (def li (require %j))
                (def made (ev/take ((get-in li ['refresh :value]) %j)))
                (def done (ev/thread-chan 1))
                (ev/thread (fn [] (ev/give done ((get-in li ['load :value]) %j :kernel))) nil :n)
                (prin (string/format "%%j" [made ((get-in li ['load :value]) %j) (ev/take done)]))```
                (string root "/src/launch_image") root root root))
    (def p (os/spawn ["janet" "-e" code] :p {:out :pipe}))
    (def out (:read (p :out) :all))
    (os/proc-wait p)
    (is= [[:ok] :loaded :loaded] (parse (string out)))))

(report)
