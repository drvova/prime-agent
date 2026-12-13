# Where the native shims (csrc/: tls, slice, tty) are: PRIME_AGENT_NATIVE,
# else build/ beside src/, which is where `make janet-native` builds them in
# a checkout and where the release archive keeps them beside its binary. The
# default follows this file, never the process's working directory.

(def- src-dir
  (let [f (dyn :current-file)
        abs (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))]
    (string/slice abs 0 (- (length abs) (length "/std/natives.janet")))))

(defn native-dir
  "The directory holding the built shims."
  []
  (or (os/getenv "PRIME_AGENT_NATIVE")
      (string (string/slice src-dir 0 (- (length src-dir) 4)) "/build")))

(defn function
  "The function `name` of the shim `module` (fs, tls, ...), loaded from native-dir."
  [module name]
  (get-in (native (string (native-dir) "/" module ".so")) [(symbol name) :value]))
