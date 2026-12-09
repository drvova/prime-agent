# `grep`: lines that match a pattern, in files, directories, or the
# command's input (pa-shell util/grep.rs).
#
# Options: -E -F -G -i -y -v -n -c -l -L -r -R -w -x -o -q -s -h -H -a -I,
# -e PATTERN, -f FILE, -m N, -A N, -B N, -C N, -N, --include=GLOB,
# --exclude=GLOB, --exclude-dir=GLOB, --color=never|auto. A directory's
# entries are searched in name order.

(import ../streams :as io)
(import ../regex :as re)
(import ../expand :as ex)
(import ./invocation :as inv)

(defn- count-of [v]
  (or (and (peg/match ~(* (some (range "09")) -1) v) (scan-number v))
      (inv/unsupported (string "the count " v))))

(defn- walk
  "The files under directory `dir` (shown as `shown`), in name order, links not followed."
  [dir shown keep-file keep-dir out]
  (each name (sort (os/dir dir))
    (def p (string dir "/" name))
    (def below (if (= shown "") name (string (string/trimr shown "/") "/" name)))
    (case (os/lstat p :mode)
      :directory (when (keep-dir name) (walk p below keep-file keep-dir out))
      :file (when (keep-file name) (array/push out below))))
  out)

(defn- search
  "Search input `in` shown as `shown`; whether a line was selected."
  [u s in shown printed-before]
  (def first-chunk (io/read-chunk in))
  (def binary (and first-chunk (not (s :text)) (string/find "\0" first-chunk)))
  (when (and binary (s :skip-binary)) (break false))
  (when first-chunk (put in :pending (buffer first-chunk)) (put in :pos 0))
  (defn prefix [sep n]
    (string (if (s :names) (string shown sep) "") (if (s :numbers) (string n sep) "")))
  (var selected 0) (var n 0)
  (def held @[])
  (var last-printed 0) (var trailing 0) (var first-group true) (var binary-match false)
  (var going true)
  (var line (io/read-line in))
  (while (and going line)
    (++ n)
    (def matched (not= (truthy? (s :invert)) (truthy? (re/find (s :rx) line))))
    (if (not matched)
      (cond
        (and (= (s :mode) :lines) (pos? trailing))
        (do (-- trailing) (inv/out u (prefix "-" n) line "\n") (set last-printed n))
        (pos? (s :before))
        (do (array/push held [n line]) (when (> (length held) (s :before)) (array/remove held 0))))
      (do
        (++ selected)
        (case (s :mode)
          :quiet (set going false)
          :names (set going false)
          :lines
          (if binary
            (do (set binary-match true) (set going false))
            (do
              (def context (or (pos? (s :before)) (pos? (s :after))))
              (def first-held (if (empty? held) n ((first held) 0)))
              (def apart (or first-group (> first-held (inc last-printed))))
              (set first-group false)
              (when (and context (printed-before) apart) (inv/out u "--\n"))
              (each [hn hl] held (inv/out u (prefix "-" hn) hl "\n"))
              (array/clear held)
              (if (s :only)
                (do (var at 0)
                  (while (def m (and (<= at (length line)) (re/find (s :rx) line at)))
                    (if (= (m :end) (m :start))
                      (set at (inc (m :end)))
                      (do (unless (s :invert) (inv/out u (prefix ":" n) (string/slice line (m :start) (m :end)) "\n"))
                        (set at (m :end))))))
                (inv/out u (prefix ":" n) line "\n"))
              (set last-printed n)
              (printed-before true)
              (set trailing (s :after)))))
        (when (and (s :limit) (>= selected (s :limit))) (set going false))))
    (set line (when going (io/read-line in))))
  (when binary-match (inv/err u "grep: " shown ": binary file matches\n"))
  (case (s :mode)
    :count (inv/out u (if (s :names) (string shown ":") "") selected "\n")
    :names (when (pos? selected) (inv/out u shown "\n"))
    :names-without (when (zero? selected) (inv/out u shown "\n")))
  (pos? selected))

(defn grep
  "`grep [OPTION]... PATTERNS [FILE]...`"
  [u]
  (var syntax :basic) (var mode :lines) (var names nil)
  (def o @{:before 0 :after 0})
  (var patterns nil)
  (def pattern-files @[])
  (def include @[]) (def exclude @[]) (def exclude-dir @[])
  (def operands @[])
  (def args (u :args))
  (var i 0)
  (var only-operands false)
  (defn value [a j]
    # An option's value: attached, or the next argument.
    (if (< j (length a)) (string/slice a j) (or (get args (++ i)) (inv/unsupported (string a " without a value")))))
  (defn glob [p] (ex/compile-pattern [[p true]]))
  (defn add-patterns [text] (set patterns (array/concat (or patterns @[]) (string/split "\n" text))))
  (defn short [c a j]
    # Handle short option `c` of argument `a` at `j`; returns :took when it took the rest.
    (case c
      69 (set syntax :extended) 70 (set syntax :fixed) 71 (set syntax :basic)
      105 (put o :icase true) 121 (put o :icase true) 118 (put o :invert true) 110 (put o :numbers true)
      99 (set mode :count) 108 (set mode :names) 76 (set mode :names-without) 113 (set mode :quiet)
      114 (put o :recursive true) 82 (put o :recursive true) 119 (put o :word true) 120 (put o :line true)
      111 (put o :only true) 115 (put o :silent true) 104 (set names false) 72 (set names true)
      97 (put o :text true) 73 (put o :skip-binary true)
      101 (do (add-patterns (value a j)) :took)
      102 (do (array/push pattern-files (value a j)) :took)
      109 (do (put o :limit (count-of (value a j))) :took)
      65 (do (put o :after (count-of (value a j))) :took)
      66 (do (put o :before (count-of (value a j))) :took)
      67 (do (def v (count-of (value a j))) (put o :before v) (put o :after v) :took)
      (if (<= 48 c 57)
        (let [d (count-of (string/slice a (dec j)))] (put o :before d) (put o :after d) :took)
        (inv/unsupported (string "option -" (string/from-bytes c))))))
  (while (< i (length args))
    (def a (args i))
    (cond
      (or only-operands (= a "-") (not (string/has-prefix? "-" a))) (array/push operands a)
      (= a "--") (set only-operands true)
      (string/has-prefix? "--" a)
      (let [eq (string/find "=" a)
            name (if eq (string/slice a 2 eq) (string/slice a 2))
            v (fn [] (if eq (string/slice a (inc eq)) (or (get args (++ i)) (inv/unsupported (string a " without a value")))))]
        (case name
          "extended-regexp" (set syntax :extended) "fixed-strings" (set syntax :fixed) "basic-regexp" (set syntax :basic)
          "ignore-case" (put o :icase true) "invert-match" (put o :invert true) "line-number" (put o :numbers true)
          "count" (set mode :count) "files-with-matches" (set mode :names) "files-without-match" (set mode :names-without)
          "quiet" (set mode :quiet) "silent" (set mode :quiet) "recursive" (put o :recursive true)
          "dereference-recursive" (put o :recursive true) "word-regexp" (put o :word true) "line-regexp" (put o :line true)
          "only-matching" (put o :only true) "no-messages" (put o :silent true) "no-filename" (set names false)
          "with-filename" (set names true) "text" (put o :text true)
          "regexp" (add-patterns (v)) "file" (array/push pattern-files (v)) "max-count" (put o :limit (count-of (v)))
          "after-context" (put o :after (count-of (v))) "before-context" (put o :before (count-of (v)))
          "context" (let [n (count-of (v))] (put o :before n) (put o :after n))
          "include" (array/push include (glob (v))) "exclude" (array/push exclude (glob (v)))
          "exclude-dir" (array/push exclude-dir (glob (v)))
          "color" (unless (index-of (v) ["never" "auto"]) (inv/unsupported "--color=always"))
          "colour" (unless (index-of (v) ["never" "auto"]) (inv/unsupported "--color=always"))
          (inv/unsupported (string "option --" name))))
      (do (var j 1)
        (while (< j (length a))
          (if (= :took (short (a j) a (inc j))) (set j (length a)) (++ j)))))
    (++ i))
  (var unreadable false)
  (each f pattern-files
    (if-let [text (inv/read-text u f (fn [why] (inv/err u "grep: " f ": " why "\n")))]
      (set patterns (array/concat (or patterns @[]) (inv/lines-of text)))
      (set unreadable true)))
  (def usage (and (nil? patterns) (empty? operands)))
  (when usage
    (inv/err u "Usage: grep [OPTION]... PATTERNS [FILE]...\nTry 'grep --help' for more information.\n"))
  (def patterns (or patterns (unless usage (let [first-operand (first operands)] (array/remove operands 0) (string/split "\n" first-operand)))))
  (def rx (unless (or usage unreadable)
            (try (re/compile-all patterns :extended (= syntax :extended) :fixed (= syntax :fixed)
                                 :icase (o :icase) :word (o :word) :line (o :line))
              ([e] (inv/err u "grep: " e "\n") nil))))
  (when (nil? rx) (break 2))
  (def keep-file (fn [name] (and (or (empty? include) (some |(ex/pattern-match? $ name) include))
                                 (not (some |(ex/pattern-match? $ name) exclude)))))
  (def keep-dir (fn [name] (not (some |(ex/pattern-match? $ name) exclude-dir))))
  (def files @[])
  (var trouble false)
  (if (empty? operands)
    (if (o :recursive) (walk (u :cwd) "" keep-file keep-dir files) (array/push files "-"))
    (each op operands
      (def p (inv/path u op))
      (if (and (not= op "-") (= :directory (os/stat p :mode)))
        (if (o :recursive)
          (walk p op keep-file keep-dir files)
          (do (unless (o :silent) (inv/err u "grep: " op ": Is a directory\n")) (set trouble true)))
        (array/push files op))))
  (def s {:rx rx :mode mode :invert (o :invert) :numbers (o :numbers) :only (o :only) :limit (o :limit)
          :before (o :before) :after (o :after) :text (o :text) :skip-binary (o :skip-binary)
          :names (if (nil? names) (or (truthy? (o :recursive)) (> (length operands) 1)) names)})
  (var printed false)
  (defn printed-before [&opt v] (when v (set printed true)) printed)
  (var any false)
  (var quit false)
  (each f files
    (unless quit
      (when-let [in (inv/open-input u f (fn [why] (unless (o :silent) (inv/err u "grep: " f ": " why "\n")) (set trouble true)))]
        (when (search u s in (if (= f "-") "(standard input)" f) printed-before)
          (set any true)
          (when (= mode :quiet) (set quit true))))))
  (cond (and quit any) 0 trouble 2 any 0 1))
