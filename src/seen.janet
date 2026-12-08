# Which lines of which files a session has read, so an edit of lines it has
# not read (or of a file changed on disk since) carries a note to check it.
# Ported from pa-core's `files/seen_lines.rs`. State is a table the kernel
# keeps: {path {:stamp [size mtime] :ranges [[first last] ...] :tick n}}.

(def max-files "Files remembered at most (the least recent is forgotten)." 256)
(def max-ranges "Ranges kept per file." 64)

(defn stamp "A file's size and modification time, or nil." [path]
  (when-let [st (os/stat path)] [(st :size) (st :modified)]))

(defn- add-range [ranges first last]
  (if (< last first)
    ranges
    (do
      (var f first) (var l last)
      (def kept @[])
      (each [s e] ranges
        (if (or (< (inc e) f) (< (inc l) s))
          (array/push kept [s e])
          (do (set f (min f s)) (set l (max l e)))))
      (array/push kept [f l])
      (sort-by |($ 0) kept)
      (when (> (length kept) max-ranges) (array/remove kept 0))
      kept)))

(defn- covers? [ranges first last]
  (some (fn [[s e]] (and (<= s first) (<= last e))) ranges))

(defn- touch [seen path]
  (def tick ((update seen :tick |(inc (or $ 0))) :tick))
  (unless (seen :files) (put seen :files @{}))
  (def files (seen :files))
  (when (and (>= (length files) max-files) (not (files path)))
    (def oldest (first (sort-by |(get-in files [$ :tick]) (keys files))))
    (put files oldest nil))
  [files tick])

(defn read "Record that lines first..last of `path` were read." [seen path first last]
  (def [files tick] (touch seen path))
  (def st (stamp path))
  (def entry (or (files path) @{:stamp st :ranges @[]}))
  (unless (= (entry :stamp) st) (put entry :ranges @[]) (put entry :stamp st))
  (put entry :tick tick)
  (put entry :ranges (add-range (entry :ranges) first last))
  (put files path entry))

(defn written "Record that `path` was written whole with `lines` lines." [seen path lines]
  (def [files tick] (touch seen path))
  (put files path @{:stamp (stamp path) :tick tick :ranges (add-range @[] 1 lines)}))

(defn edited
  ```Record an edit replacing `removed` lines at line `first` with `added`
  lines; `before` is the file's stamp before the write. Returns nil, or the
  note to show: :file (never read), :changed-on-disk or :lines.```
  [seen path before first removed added]
  (def [files tick] (touch seen path))
  (def entry (files path))
  (def last-checked (max first (+ first (max removed 1) -1)))
  (def unread
    (cond
      (nil? entry) :file
      (not= (entry :stamp) before) :changed-on-disk
      (covers? (entry :ranges) first last-checked) nil
      :lines))
  (def shifted
    (if (and entry (index-of unread [nil :lines]))
      (mapcat (fn [[s e]]
                (def out @[])
                (when (< s first) (array/push out [s (min e (dec first))]))
                (def past (+ first removed))
                (when (>= e past) (array/push out [(+ (- (max s past) removed) added) (+ (- e removed) added)]))
                out)
              (entry :ranges))
      @[]))
  (put files path @{:stamp (stamp path) :tick tick
                    :ranges (if (pos? added) (add-range shifted first (+ first added -1)) shifted)})
  unread)

(defn note
  "The note an unread edit carries."
  [unread shown first last]
  (def [lines them] (if (= first last) [(string "line " first) "it"] [(string "lines " first "-" last) "them"]))
  (case unread
    :changed-on-disk (string "note: " shown " changed on disk since this session last read it; edited "
                             lines ", which may not be what was read: read " them " to check the edit")
    (string "note: edited " lines " of " shown
            ", which this session has not read in its current state: read " them " to check the edit")))
