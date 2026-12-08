# Run every test/test-*.janet in its own process; exit non-zero on any failure.
(def dir (string/slice (dyn :current-file) 0 (- (length (dyn :current-file)) (length "/run.janet"))))
(def files (sort (filter |(and (string/has-prefix? "test-" $) (string/has-suffix? ".janet" $))
                         (os/dir dir))))
(var failed @[])
(each f files
  (print "== " f)
  (def code (os/execute [(dyn *executable*) (string dir "/" f)] :p))
  (unless (zero? code) (array/push failed f)))
(if (empty? failed)
  (print "all test files passed")
  (do (print "failed: " (string/join failed ", ")) (os/exit 1)))
