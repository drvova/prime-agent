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
                                         (get-in (module/cache %j) ['root :value])]))```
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
    (def made (ev/take (launch-image/refresh tmp)))
    (def again (launch-image/refresh tmp))
    (def after (launch tmp))
    # This process is a checkout's: the release binary's launch, whose
    # modules carry its mark, does not take that image.
    (def release (launch tmp true))
    # A stamp that names another tree (an update, an edited source) is stale.
    (spit (string tmp "/build/launch.stamp") "0.0.0\n")
    (is= [[:missing nil false tmp] [:ok] nil [:loaded true false tmp] [:stale nil true tmp] [:stale nil false tmp]]
         [before made again after release (launch tmp)])))

(report)
