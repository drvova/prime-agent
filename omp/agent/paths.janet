# Path helpers shared by every module: lexical unless they say otherwise (dir?, file?,
# real-path stat or resolve through the guarded file functions).

(defn normalize-path
  "An absolute path without . and .. segments or repeated slashes; a relative path is
  taken from base (lexical, like path.resolve)."
  [base path]
  (def out @[])
  (each part (string/split "/" (if (string/has-prefix? "/" path) path (string base "/" path)))
    (case part "" nil "." nil ".." (array/pop out) (array/push out part)))
  (string "/" (string/join out "/")))

(defn parent-dir "The directory of path; \"/\" for a top-level or bare name." [path]
  (def i (last (string/find-all "/" path)))
  (if (and i (pos? i)) (string/slice path 0 i) "/"))

(defn base-name "The last segment of path." [path] (last (string/split "/" path)))

(defn file-extension "The lower-cased extension of path's base name (\".ts\"), or \"\"." [path]
  (def name (base-name path))
  (def dot (last (string/find-all "." name)))
  (if (and dot (pos? dot)) (string/ascii-lower (string/slice name dot)) ""))

(defn dir? [path] (= :directory (os/stat path :mode)))
(defn file? [path] (= :file (os/stat path :mode)))

(defn real-path "path with symlinks resolved, or path itself when it cannot be." [path]
  (or (try (os/realpath path) ([_] nil)) path))
