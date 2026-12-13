# Where the native shims (csrc/: tls, slice, tty, fs, socket) are: PRIME_AGENT_NATIVE,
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

(def- loaded
  # Each shim's environment by its path: loaded once per thread (each Janet
  # thread has its own copy of this module), not on every lookup.
  @{})

(defn module
  ```The environment of the shim `shim` (fs, tls, tty, ...), loaded from
  native-dir the first time this thread asks for it.```
  [shim]
  (def path (string (native-dir) "/" shim ".so"))
  (unless (loaded path) (put loaded path (native path)))
  (loaded path))

(defn function
  "The function `name` of the shim `shim`, as `module` loads it."
  [shim name]
  (get-in (module shim) [(symbol name) :value]))

(defn connect
  ```A stream connected to `host`:`port` (or, with host :unix, to the unix
  socket at `port`), as net/connect's: csrc/socket.c's connect, since
  Janet 1.37's net/connect runs a pending connect's completion inside a
  collection, which frees the refused connect's error while the scheduler
  still holds it (heap corruption) or resumes an unfinished connect as
  done. Use this, never net/connect.```
  [host port]
  ((function "socket" "connect") host port))
