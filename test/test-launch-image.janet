# The release binary's launch image (src/launch_image.janet): made on a
# thread for the tree it serves, loaded by a launch only while its stamp
# names that tree, and holding the modules as the binary loads them.
(use ./harness)
(import ../src/launch_image :as launch-image)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-launch-image-" (os/time) "-" (math/floor (* 1000 (os/clock)))))
(def src (let [f (dyn :current-file)
               abs (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))]
           (string (string/slice abs 0 (- (length abs) (length "/test/test-launch-image.janet"))) "/src")))

(defn- launch
  # What a launch from `root` sees once it loaded the image: the load's
  # outcome, whether `require` answered main from it, and the release mark a
  # module took as it loaded.
  [root]
  # The bootstrap of csrc/standalone.c, run by a plain `janet`.
  (def code (string/format
              ```(array/insert module/paths 0 [":all:.janet" :source |(string/has-prefix? "/" $)])
              (def li (require %j))
              (def loaded ((get-in li ['load :value]) %j))
              (def cached (module/cache %j))
              (def main (require %j))
              (def platform (module/cache %j))
              (prin (string/format "%%j" [loaded (and cached (= cached main) true)
                                         (get-in platform ['release-build :value])]))```
              (string root "/src/launch_image") root (string root "/src/main.janet")
              (string root "/src/main") (string root "/src/telemetry/platform.janet")))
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
    (def made (ev/take (launch-image/refresh tmp)))
    (def again (launch-image/refresh tmp))
    (def after (launch tmp))
    # A stamp that names another tree (an update, an edited source) is stale.
    (spit (string tmp "/build/launch.stamp") "0.0.0\n")
    (is= [[:missing nil false] [:ok] nil [:loaded true true] [:stale nil false]]
         [before made again after (launch tmp)])))

(report)
