# Files the Rust release and this port both write under its lock protocol: a
# lock directory `<file>.lock` beside the file (taken over once it is ten
# seconds old: its writer died), and an owner-only atomic replace.

(import ./std/json :as json)

(def- stale-after 10)

(defn with-lock
  ```Call (f) holding `path`'s lock directory; tries for about two seconds,
  then raises naming the file.```
  [path f]
  (def lock (string path ".lock"))
  (var held false)
  (for _ 0 100
    (when (try (do (os/mkdir lock) true) ([_] false))
      (set held true)
      (break))
    (when-let [m (os/stat lock :modified)]
      (when (> (- (os/time) m) stale-after) (try (os/rmdir lock) ([_] nil))))
    (ev/sleep 0.02))
  (unless held (errorf "could not lock %s (held by another writer)" path))
  (defer (try (os/rmdir lock) ([_] nil))
    (f)))

(defn parent-dir
  "The directory part of `path` (\".\" for a bare name)."
  [path]
  (if-let [cut (last (string/find-all "/" path))]
    (if (zero? cut) "/" (string/slice path 0 cut))
    "."))

(defn make-dirs
  "Create `dir` and its missing parents."
  [dir]
  (unless (or (empty? dir) (os/stat dir))
    (make-dirs (parent-dir dir))
    (os/mkdir dir)))

(defn write-private
  ```Replace `path` with `text` atomically (a temporary file renamed over it),
  readable by its owner only; missing directories are created.```
  [path text]
  (make-dirs (parent-dir path))
  (def tmp (string path ".tmp-" (string/join (map |(string/format "%02x" $) (os/cryptorand 4)))))
  (def f (file/open tmp :w))
  (os/chmod tmp 8r600)
  (file/write f text)
  (file/flush f)
  (file/close f)
  (os/rename tmp path))

(defn pretty-json
  ```The value as indented JSON (two spaces, keys sorted), the shape of the
  settings documents the Rust release writes, with a final newline.```
  [v]
  (def buf @"")
  (defn emit [x indent]
    (def pad (string/repeat "  " (inc indent)))
    (cond
      (and (dictionary? x) (not (empty? x)))
      (do
        (buffer/push buf "{\n")
        (def ks (sort (map string (keys x))))
        (eachp [i k] ks
          (buffer/push buf pad (json/encode-string k) ": ")
          (emit (if (has-key? x (keyword k)) (get x (keyword k)) (get x k)) (inc indent))
          (buffer/push buf (if (< i (dec (length ks))) ",\n" "\n")))
        (buffer/push buf (string/repeat "  " indent) "}"))
      (and (indexed? x) (not (empty? x)))
      (do
        (buffer/push buf "[\n")
        (eachp [i item] x
          (buffer/push buf pad)
          (emit item (inc indent))
          (buffer/push buf (if (< i (dec (length x))) ",\n" "\n")))
        (buffer/push buf (string/repeat "  " indent) "]"))
      (buffer/push buf (json/encode-string x))))
  (emit v 0)
  (buffer/push buf "\n")
  (string buf))
