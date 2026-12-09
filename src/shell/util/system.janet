# The machine and the shell's environment: sleep, env, printenv, which,
# date, uname, whoami (pa-shell util/system.rs); and xargs, which runs its
# command on the shell that runs it (pa-shell util/xargs.rs).

(import ../streams :as io)
(import ./invocation :as inv)

(defn sleep
  "`sleep NUMBER[smhd]...`"
  [u]
  (if (empty? (u :args))
    (inv/usage u "missing operand")
    (do
      (def secs (sum (map |(let [m (peg/match ~(* (number (some (+ (range "09") "."))) (<- (? (set "smhd")))
                                                  -1) $)]
                             (unless m (inv/unsupported (string "the interval " $)))
                             (* (m 0) (case (m 1) "m" 60 "h" 3600 "d" 86400 1)))
                          (u :args))))
      (ev/sleep secs)
      0)))

(defn env
  "`env` and `printenv [VARIABLE...]`: the shell's exported variables. `env`
  with anything to set or run is the program's."
  [u]
  (def vars ((u :environment)))
  (def wanted (u :args))
  (each a wanted
    (when (or (= (u :name) "env") (string/has-prefix? "-" a)) (inv/unsupported (string "the operand " a))))
  (if (empty? wanted)
    (do (each k (sort (keys vars)) (inv/out u k "=" (vars k) "\n")) 0)
    (do (var status 0)
      (each w wanted (if-let [v (vars w)] (inv/out u v "\n") (set status 1)))
      status)))

(defn which
  "`which NAME...`: the program a name runs, or that the shell runs it itself."
  [u]
  (var status 0)
  (each name (u :args)
    (when (string/has-prefix? "-" name) (inv/unsupported (string "option " name)))
    (cond
      ((u :find-program) name) (inv/out u ((u :find-program) name) "\n")
      ((u :utility?) name) (inv/out u name ": Prime Agent built-in\n")
      (set status 1)))
  status)

(def- day-names ["Sunday" "Monday" "Tuesday" "Wednesday" "Thursday" "Friday" "Saturday"])
(def- month-names ["January" "February" "March" "April" "May" "June" "July" "August" "September"
                   "October" "November" "December"])

(defn strftime
  "Format `t` (seconds since the epoch, UTC) with a strftime `format`; nil
  for a conversion it does not know."
  [format t]
  (def d (os/date (math/floor t)))
  (def out @"")
  (var ok true)
  (var i 0)
  (while (< i (length format))
    (def c (format i))
    (if (and (= c 37) (< (inc i) (length format)))
      (let [k (format (inc i))
            two |(string/format "%02d" $)]
        (+= i 2)
        (buffer/push out
                     (case k
                       89 (string (d :year)) 109 (two (inc (d :month))) 100 (two (inc (d :month-day)))
                       101 (string/format "%2d" (inc (d :month-day))) 72 (two (d :hours)) 77 (two (d :minutes))
                       83 (two (d :seconds)) 115 (string (math/floor t)) 106 (string/format "%03d" (inc (d :year-day)))
                       97 (string/slice (day-names (d :week-day)) 0 3) 65 (day-names (d :week-day))
                       98 (string/slice (month-names (d :month)) 0 3) 104 (string/slice (month-names (d :month)) 0 3)
                       66 (month-names (d :month)) 121 (two (% (d :year) 100)) 90 "UTC" 122 "+0000"
                       70 (string (d :year) "-" (two (inc (d :month))) "-" (two (inc (d :month-day))))
                       84 (string (two (d :hours)) ":" (two (d :minutes)) ":" (two (d :seconds)))
                       68 (string (two (inc (d :month))) "/" (two (inc (d :month-day))) "/" (two (% (d :year) 100)))
                       112 (if (< (d :hours) 12) "AM" "PM") 73 (two (let [h (% (d :hours) 12)] (if (= h 0) 12 h)))
                       117 (string (let [w (d :week-day)] (if (= w 0) 7 w))) 119 (string (d :week-day))
                       78 (string/format "%09d" (math/floor (* 1e9 (- t (math/floor t)))))
                       110 "\n" 116 "\t" 37 "%"
                       (do (set ok false) ""))))
      (do (buffer/push-byte out c) (++ i))))
  (when ok (string out)))

(defn date
  "`date [-u] [+FORMAT]`, in UTC: a shell whose TZ names another zone hands it to the program."
  [u]
  (var format nil)
  (each a (u :args)
    (cond
      (index-of a ["-u" "--utc" "--universal"]) nil
      (and (string/has-prefix? "+" a) (nil? format)) (set format (string/slice a 1))
      (inv/unsupported (string "the operand " a))))
  (def tz ((u :env) "TZ"))
  (unless (index-of tz [nil "" "UTC" "UTC0" "GMT" "Etc/UTC"]) (inv/unsupported (string "TZ=" tz)))
  (def text (or (strftime (or format "%a %b %e %H:%M:%S %Z %Y") (os/clock :realtime))
                (inv/unsupported (string "the format +" format))))
  (inv/out u text "\n")
  0)

(defn- uname-fields
  "The kernel's name, node, release, version and machine."
  []
  (def read |(string/trim (or (try (slurp $) ([_] nil)) "")))
  {"s" (let [t (read "/proc/sys/kernel/ostype")] (if (= t "") (string (os/which)) t))
   "n" (read "/proc/sys/kernel/hostname") "r" (read "/proc/sys/kernel/osrelease")
   "v" (read "/proc/sys/kernel/version") "m" (string (os/arch))})

(defn uname
  "`uname [-s] [-n] [-r] [-v] [-m]`"
  [u]
  (def [o rest] (inv/parse-opts (u :args) {"s" :flag "n" :flag "r" :flag "v" :flag "m" :flag
                                           :long {"kernel-name" "s" "nodename" "n" "kernel-release" "r"
                                                  "kernel-version" "v" "machine" "m"}}))
  (unless (empty? rest) (inv/unsupported (string "the operand " (rest 0))))
  (def wanted (let [w (filter o ["s" "n" "r" "v" "m"])] (if (empty? w) ["s"] w)))
  (def fields (uname-fields))
  (inv/out u (string/join (map fields wanted) " ") "\n")
  0)

(defn whoami
  "`whoami`: the name of the user the daemon runs as."
  [u]
  (unless (empty? (u :args)) (inv/unsupported (string "the operand " ((u :args) 0))))
  (def uid (os/stat "/proc/self" :uid))
  (def name (some |(let [f (string/split ":" $)] (when (= (get f 2) (string uid)) (f 0)))
                  (string/split "\n" (or (try (slurp "/etc/passwd") ([_] nil)) ""))))
  (if name
    (do (inv/out u name "\n") 0)
    (do (inv/err u "whoami: cannot find name for the current user\n") 1)))

(def- command-bytes "The most bytes of arguments one command gets (GNU's default)." (* 128 1024))

(defn- quote-word [w] (string "'" (string/replace-all "'" `'\''` w) "'"))

(defn xargs
  "`xargs [-n COUNT] [-I TEXT] [-0] [-d DELIMITER] [-r] [COMMAND [ARGUMENT...]]`"
  [u]
  (def words (u :args))
  (var per nil) (var replace nil) (var delim nil) (var run-if-empty true)
  (var at 0)
  (var done false)
  (while (and (not done) (< at (length words)) (string/has-prefix? "-" (words at)) (> (length (words at)) 1))
    (def w (words at))
    (++ at)
    (def option (if (string/has-prefix? "--" w) w (string/slice w 0 2)))
    (def attached (when (and (not (string/has-prefix? "--" w)) (> (length w) 2)) (string/slice w 2)))
    (defn value [] (or attached (do (++ at) (get words (dec at)))))
    (case option
      "-n" (set per (let [v (scan-number (or (value) ""))] (if (and v (pos? v)) v (inv/unsupported "-n without a usable value"))))
      "-I" (set replace (or (value) (inv/unsupported "-I without a usable value")))
      "-0" (set delim "\0")
      "--null" (set delim "\0")
      "-d" (set delim (let [v (value)]
                        (case v "\\n" "\n" "\\t" "\t" "\\0" "\0"
                          (if (= 1 (length (or v ""))) v (inv/unsupported "this -d delimiter")))))
      "-r" (set run-if-empty false)
      "--no-run-if-empty" (set run-if-empty false)
      "--" (set done true)
      (inv/unsupported (string "option " option))))
  (def command (if (< at (length words)) (slice words at) ["echo"]))
  (def text (io/read-all (u :in)))
  (def items
    (cond
      delim (filter |(not (empty? $)) (string/split delim text))
      replace (filter |(not (empty? $)) (map |(string/triml $ " \t") (string/split "\n" text)))
      (let [out @[] cur @""]
        (var has false)
        (var i 0)
        (while (< i (length text))
          (def c (text i))
          (cond
            (index-of c [32 9 10]) (do (when has (array/push out (string cur))) (buffer/clear cur) (set has false))
            (index-of c [39 34]) (do (set has true)
                                   (def end (or (string/find (string/from-bytes c) text (inc i)) (length text)))
                                   (buffer/push cur (string/slice text (inc i) end))
                                   (set i end))
            (= c 92) (do (set has true) (++ i) (when (< i (length text)) (buffer/push-byte cur (text i))))
            (do (set has true) (buffer/push-byte cur c)))
          (++ i))
        (when has (array/push out (string cur)))
        out)))
  (def runs @[])
  (if replace
    (each item items (array/push runs (map |(string/replace-all replace item $) command)))
    (do
      (var batch @[])
      (var size (sum (map |(inc (length (quote-word $))) command)))
      (each item items
        (def q (inc (length (quote-word item))))
        (when (and (not (empty? batch)) (or (and per (>= (length batch) per)) (> (+ size q) command-bytes)))
          (array/push runs [;command ;batch])
          (set batch @[])
          (set size (sum (map |(inc (length (quote-word $))) command))))
        (array/push batch item)
        (+= size q))
      (when (or (not (empty? batch)) (and (empty? items) run-if-empty))
        (array/push runs [;command ;batch]))))
  (var status 0)
  (var result nil)
  (each argv runs
    (unless result
      (def code ((u :run) argv {0 (io/no-input) 1 (u :out) 2 (u :err)}))
      (case code
        0 nil
        255 (do (inv/err u "xargs: " (command 0) ": exited with status 255; aborting\n") (set result 124))
        126 (set result 126)
        127 (set result 127)
        (set status 123))))
  (or result status))
