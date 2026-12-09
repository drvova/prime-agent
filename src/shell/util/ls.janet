# `ls [-a] [-A] [-l] [-1] [-d] [-h] [-F] [-p] [-R] [-t] [-S] [-r] [FILE...]`:
# one name a line, as GNU ls writes to anything but a terminal (pa-shell
# util/ls.rs). Names sort by their bytes. The long format shows times in
# UTC; a shell whose TZ names another zone hands the long format to the
# program.

(import ./invocation :as inv)
(import ./files :as files)

(defn- human
  "A size as `ls -h` prints it: powers of 1024, rounded up, one decimal below ten."
  [bytes]
  (if (< bytes 1024)
    (string bytes)
    (do
      (var v bytes) (var unit 0)
      (while (and (>= v 1024) (< unit 6)) (set v (/ v 1024)) (++ unit))
      (def suffix ("BKMGTPE" unit))
      (def tenths (/ (math/ceil (* v 10)) 10))
      (if (and (< v 10) (< tenths 10))
        (string/format "%.1f%c" tenths suffix)
        (string/format "%d%c" (math/ceil v) suffix)))))

(defn- mode-text [st]
  (def mode (st :int-permissions))
  (def out @"")
  (buffer/push out (case (st :mode) :directory "d" :link "l" :fifo "p" :socket "s" :character "c" :block "b" "-"))
  (each [shift special set unset] [[6 8r4000 "s" "S"] [3 8r2000 "s" "S"] [0 8r1000 "t" "T"]]
    (def bits (brshift mode shift))
    (buffer/push out (if (pos? (band bits 4)) "r" "-") (if (pos? (band bits 2)) "w" "-")
                 (case [(pos? (band bits 1)) (pos? (band mode special))]
                   [true false] "x" [false false] "-" [true true] set [false true] unset)))
  (string out))

(defn- id-names
  "uid or gid -> name, from /etc/passwd or /etc/group."
  [file]
  (def names @{})
  (each line (string/split "\n" (or (try (slurp file) ([_] nil)) ""))
    (def f (string/split ":" line))
    (when (>= (length f) 3) (put names (scan-number (f 2)) (f 0))))
  names)

(def- months ["Jan" "Feb" "Mar" "Apr" "May" "Jun" "Jul" "Aug" "Sep" "Oct" "Nov" "Dec"])

(defn- stamp [t]
  (def d (os/date (math/floor t)))
  (def now (os/time))
  (def recent (and (> t (- now 15778476)) (<= t now)))
  (string (months (d :month)) " " (string/format "%2d" (inc (d :month-day))) " "
          (if recent (string/format "%02d:%02d" (d :hours) (d :minutes)) (string/format " %d" (d :year)))))

(defn ls
  "`ls [-a] [-A] [-l] [-1] [-d] [-h] [-F] [-p] [-R] [-t] [-S] [-r] [FILE...]`"
  [u]
  (def [o operands] (inv/parse-opts (u :args) {"a" :flag "A" :flag "l" :flag "1" :flag "h" :flag "F" :flag "p" :flag
                                               "R" :flag "d" :flag "t" :flag "S" :flag "r" :flag
                                               :long {"all" "a" "almost-all" "A" "human-readable" "h" "classify" "F"
                                                      "recursive" "R" "directory" "d" "reverse" "r" "color" :color "colour" :color}}))
  (when-let [c (o :color)] (unless (index-of c ["never" "auto"]) (inv/unsupported "--color=always")))
  (when (o "l")
    (def tz ((u :env) "TZ"))
    (unless (index-of tz [nil "" "UTC" "UTC0" "GMT" "Etc/UTC"]) (inv/unsupported (string "TZ=" tz))))
  (def users (when (o "l") (id-names "/etc/passwd")))
  (def groups (when (o "l") (id-names "/etc/group")))
  (defn entry [name p]
    (when-let [st (os/lstat p)]
      (def link (= (st :mode) :link))
      @{:name name :st st :target (when link (try (os/readlink p) ([_] nil)))
        :directory (if link (= :directory (os/stat p :mode)) (= (st :mode) :directory))}))
  (defn mark [e]
    (def m ((e :st) :mode))
    (cond
      (and (or (o "F") (o "p")) (= m :directory)) "/"
      (not (o "F")) ""
      (= m :link) "@" (= m :fifo) "|" (= m :socket) "="
      (pos? (band ((e :st) :int-permissions) 8r111)) "*"
      ""))
  (defn print-entries [entries total]
    (def key (cond (o "t") (fn [e] [(- ((e :st) :modified)) (e :name)])
                   (o "S") (fn [e] [(- ((e :st) :size)) (e :name)])
                   (fn [e] (e :name))))
    (def sorted (sort-by key entries))
    (def sorted (if (o "r") (reverse sorted) sorted))
    (if (not (o "l"))
      (each e sorted (inv/out u (e :name) (mark e) "\n"))
      (do
        (def rows (seq [e :in sorted]
                    (def st (e :st))
                    {:mode (mode-text st) :links (string (st :nlink))
                     :owner (or (get users (st :uid)) (string (st :uid)))
                     :group (or (get groups (st :gid)) (string (st :gid)))
                     :size (if (o "h") (human (st :size)) (string (st :size)))
                     :blocks (math/floor (/ (or (st :blocks) 0) 2))}))
        (when total
          (def blocks (sum (map |($ :blocks) rows)))
          (inv/out u "total " (if (o "h") (human (* blocks 1024)) blocks) "\n"))
        (defn width [k] (max 0 ;(map |(length ($ k)) rows)))
        (def [wl wo wg ws] (map width [:links :owner :group :size]))
        (eachp [k e] sorted
          (def r (rows k))
          (inv/out u (r :mode) " " (string/format (string "%" wl "s") (r :links)) " "
                   (string/format (string "%-" wo "s") (r :owner)) " " (string/format (string "%-" wg "s") (r :group)) " "
                   (string/format (string "%" ws "s") (r :size)) " " (stamp ((e :st) :modified)) " " (e :name)
                   (if (e :target) (string " -> " (e :target)) (mark e)) "\n")))))
  (def operands (if (empty? operands) ["."] operands))
  (var status 0)
  (def plain @[])
  (def dirs @[])
  (each op (sort (array/slice operands))
    (if-let [e (entry op (inv/path u op))]
      (if (and (e :directory) (not (o "d")) (not (and (o "l") (e :target) (not (string/has-suffix? "/" op)))))
        (array/push dirs op)
        (array/push plain e))
      (do (inv/err u "ls: cannot access " (files/quoted op) ": No such file or directory\n") (set status 2))))
  (var first (empty? plain))
  (def headers (or (o "R") (> (length operands) 1)))
  (print-entries plain false)
  (def stack (reverse dirs))
  (while (def d (array/pop stack))
    (def p (inv/path u d))
    (if-let [names (try (os/dir p) ([_] nil))]
      (do
        (def entries (keep |(entry $ (string p "/" $)) (filter |(or (o "a") (o "A") (not (string/has-prefix? "." $))) names)))
        (when (o "a") (each s ["." ".."] (when-let [e (entry s (string p "/" s))] (array/push entries e))))
        (when headers (inv/out u (if first "" "\n") d ":\n"))
        (set first false)
        (when (o "R")
          (def below (seq [e :in entries :when (and (= ((e :st) :mode) :directory) (not (index-of (e :name) ["." ".."])))]
                       (string (string/trimr d "/") "/" (e :name))))
          (array/concat stack (reverse (sort below))))
        (print-entries entries true))
      (do (inv/err u "ls: cannot open directory " (files/quoted d) ": Permission denied\n") (set status (max status 1)))))
  status)
