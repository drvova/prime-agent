# Lines of text: sort, uniq, cut, tr, seq, yes (pa-shell util/text.rs).
# Each implements the options named in its doc as GNU coreutils does under
# LC_ALL=C; text is bytes throughout.

(import ../streams :as io)
(import ./invocation :as inv)
(import ./files :as files)

(def- number-prefix-peg (peg/compile ~(* (any (set " \t")) (<- (* (? "-") (any (range "09")) (? (* "." (any (range "09")))))))))
(def- blank-fields-peg (peg/compile ~(any (<- (* (any (set " \t")) (some (if-not (set " \t") 1)))))))

(defn- number-prefix
  "The number a line starts with as `sort -n` reads it (0 when none)."
  [s]
  (def m (peg/match number-prefix-peg s))
  (or (and m (scan-number (m 0))) 0))

(defn- fields-of
  "Fields of `line` split as sort does: by `sep`, or blanks starting each field."
  [line sep]
  (if sep
    (string/split sep line)
    (peg/match blank-fields-peg line)))

(defn- key-text
  "The text a key [first last opts] spans in `line`."
  [line [first-f last-f kopts] sep]
  (def fs (fields-of line sep))
  (def from (dec first-f))
  (def to (or last-f (length fs)))
  (var t (string/join (slice fs (min from (length fs)) (max (min from (length fs)) (min (length fs) to))) (or sep "")))
  (when (and sep (nil? last-f)) (set t (string/join (slice fs (min from (length fs))) sep)))
  (if (kopts "b") (string/triml t " \t") t))

(defn sort-cmd
  "`sort [-r] [-n] [-u] [-f] [-b] [-s] [-t SEP] [-k FIRST[,LAST][bfnr]]... [-o FILE] [FILE...]`"
  [u]
  (def [o files] (inv/parse-opts (u :args) {"r" :flag "n" :flag "u" :flag "f" :flag "b" :flag "s" :flag
                                            "t" :arg "k" :arg "o" :arg
                                            :long {"reverse" "r" "numeric-sort" "n" "unique" "u" "ignore-case" "f"
                                                   "ignore-leading-blanks" "b" "stable" "s" "field-separator" "t"
                                                   "key" "k" "output" "o"}}))
  (def sep (o "t"))
  (when (and sep (not= 1 (length sep))) (inv/unsupported "a multi-character separator"))
  (def keys (seq [k :in (get o [:all "k"] [])]
              (def m (or (peg/match ~(* (number (some (range "09"))) (? (* "." (some (range "09")))) (<- (any (set "bfnr")))
                                        (? (* "," (number (some (range "09"))) (? (* "." (some (range "09")))) (<- (any (set "bfnr"))))) -1) k)
                         (inv/unsupported (string "the key " k))))
              (def kopts (tabseq [c :in (string (get m 1 "") (get m 3 ""))] (string/from-bytes c) true))
              [(m 0) (get m 2) kopts]))
  (def global @{"n" (o "n") "f" (o "f") "r" (o "r") "b" (o "b")})
  (var status 0)
  (def lines @[])
  (each f (if (empty? files) ["-"] files)
    (when-let [text (inv/read-text u f (fn [why] (inv/err u "sort: cannot read: " f ": " why "\n") (set status 2)))]
      (array/concat lines (inv/lines-of text))))
  (when (= status 0)
    # Each line's keys are read once: [value reverse] per key, then compared in turn.
    (defn key-of [text kopts]
      (def ko (if (some kopts ["n" "f" "r" "b"]) kopts global))
      (def t (if (ko "f") (string/ascii-upper text) text))
      [(if (ko "n") (number-prefix t) t) (ko "r")])
    (defn keys-of [line]
      (if (empty? keys)
        [(key-of (if (o "b") (string/triml line " \t") line) global)]
        (map |(key-of (key-text line $ sep) ($ 2)) keys)))
    (defn compare-lines [[la ia ka] [lb ib kb]]
      (var c 0)
      (for i 0 (length ka)
        (when (= c 0)
          (def [va r] (ka i))
          (def d (compare va ((kb i) 0)))
          (set c (if r (- d) d))))
      (when (and (= c 0) (not (o "s")) (not (o "u")))
        (set c (if (o "r") (compare lb la) (compare la lb))))
      c)
    # A bottom-up merge sort: stable, and n log n on input already in order
    # (Janet's `sort` with a comparator function is not, on 50,000 lines).
    (var sorted (seq [i :range [0 (length lines)]] [(lines i) i (keys-of (lines i))]))
    (var spare (array/new-filled (length sorted)))
    (def n (length sorted))
    (var width 1)
    (while (< width n)
      (var lo 0)
      (while (< lo n)
        (def mid (min n (+ lo width)))
        (def hi (min n (+ lo width width)))
        (var i lo) (var j mid)
        (for k lo hi
          (if (and (< i mid) (or (>= j hi) (<= (compare-lines (sorted i) (sorted j)) 0)))
            (do (put spare k (sorted i)) (++ i))
            (do (put spare k (sorted j)) (++ j))))
        (set lo hi))
      (def t sorted) (set sorted spare) (set spare t)
      (*= width 2))
    (def kept (if (o "u")
                (let [out @[]]
                  (each x sorted (when (or (empty? out) (not= 0 (compare-lines (last out) x))) (array/push out x)))
                  out)
                sorted))
    (def text (string/join (map |(string ($ 0) "\n") kept)))
    (if-let [target (o "o")]
      (spit (inv/path u target) text)
      (inv/out u text)))
  status)

(defn uniq
  "`uniq [-c] [-d] [-u] [-i] [INPUT]`"
  [u]
  (def [o files] (inv/parse-opts (u :args) {"c" :flag "d" :flag "u" :flag "i" :flag
                                            :long {"count" "c" "repeated" "d" "unique" "u" "ignore-case" "i"}}))
  (var status 0)
  (when-let [in (inv/open-input u (get files 0 "-") (fn [why] (inv/err u "uniq: " (files 0) ": " why "\n") (set status 1)))]
    (var prev nil) (var n 0)
    (defn same [a b] (if (o "i") (= (string/ascii-lower a) (string/ascii-lower b)) (= a b)))
    (defn flush []
      (when (and prev (or (not (o "d")) (> n 1)) (or (not (o "u")) (= n 1)))
        (inv/out u (if (o "c") (string/format "%7d " n) "") prev "\n")))
    (while (def l (io/read-line in))
      (if (and prev (same prev l)) (++ n) (do (flush) (set prev l) (set n 1))))
    (flush))
  status)

(defn- list-ranges
  "A cut LIST as [lo hi] pairs, 1-based and inclusive."
  [list]
  (seq [part :in (string/split "," list)]
    (def m (or (peg/match ~(+ (* (number (some (range "09"))) "-" (number (some (range "09"))) -1) (* (number (some (range "09"))) "-" -1 (constant :open))
                              (* "-" (number (some (range "09"))) -1 (constant :from-one)) (* (number (some (range "09"))) -1)) part)
               (inv/unsupported (string "the list " list))))
    (cond
      (= 1 (length m)) [(m 0) (m 0)]
      (= (m 1) :open) [(m 0) math/inf]
      (= (m 1) :from-one) [1 (m 0)]
      [(m 0) (m 1)])))

(defn cut
  "`cut (-f LIST [-d DELIMITER] [-s] | -c LIST | -b LIST) [--output-delimiter=TEXT] [FILE...]`"
  [u]
  (def [o files] (inv/parse-opts (u :args) {"d" :arg "f" :arg "c" :arg "b" :arg "s" :flag
                                            :long {"delimiter" "d" "fields" "f" "characters" "c" "bytes" "b"
                                                   "only-delimited" "s" "output-delimiter" :output-delimiter}}))
  (def d (or (o "d") "\t"))
  (when (not= 1 (length d)) (inv/unsupported "a multi-byte delimiter"))
  (def list (or (o "f") (o "c") (o "b")))
  (if (nil? list)
    (inv/usage u "you must specify a list of bytes, characters, or fields")
    (do
      (def ranges (list-ranges list))
      (defn picked? [k] (some (fn [[a b]] (<= a k b)) ranges))
      (def out-d (let [x (o :output-delimiter)] (if (string? x) x d)))
      (var status 0)
      (each f (if (empty? files) ["-"] files)
        (when-let [in (inv/open-input u f (fn [why] (inv/err u "cut: " f ": " why "\n") (set status 1)))]
          (while (def l (io/read-line in))
            (if (o "f")
              (if (string/find d l)
                (let [fs (string/split d l)]
                  (inv/out u (string/join (keep |(when (picked? (inc $)) (fs $)) (range (length fs))) out-d) "\n"))
                (unless (o "s") (inv/out u l "\n")))
              (inv/out u (string/from-bytes ;(keep |(when (picked? (inc $)) (l $)) (range (length l)))) "\n")))))
      status)))

(def- tr-classes
  {"lower" |(<= 97 $ 122) "upper" |(<= 65 $ 90) "digit" |(<= 48 $ 57)
   "alpha" |(or (<= 97 $ 122) (<= 65 $ 90)) "alnum" |(or (<= 97 $ 122) (<= 65 $ 90) (<= 48 $ 57))
   "space" |(index-of $ [32 9 10 11 12 13]) "blank" |(index-of $ [32 9])
   "punct" |(or (<= 33 $ 47) (<= 58 $ 64) (<= 91 $ 96) (<= 123 $ 126))
   "xdigit" |(or (<= 48 $ 57) (<= 97 $ 102) (<= 65 $ 70)) "cntrl" |(or (< $ 32) (= $ 127))
   "print" |(<= 32 $ 126) "graph" |(<= 33 $ 126)})

(defn- tr-set
  "The bytes a tr set names, in order: escapes, ranges and [:class:] names."
  [s]
  (def out @[])
  (var i 0)
  (defn byte-at [j]
    (if (and (= (get s j) 92) (< (inc j) (length s)))
      (let [e (s (inc j))]
        [(case e 110 10 116 9 114 13 92 92 97 7 98 8 102 12 118 11
           (if (<= 48 e 55)
             (let [m ((peg/match ~(<- (between 1 3 (range "07"))) s (inc j)) 0)] (scan-number m 8))
             e))
         (if (<= 48 e 55) (+ 1 (length ((peg/match ~(<- (between 1 3 (range "07"))) s (inc j)) 0))) 2)])
      [(s j) 1]))
  (while (< i (length s))
    (cond
      (and (= (s i) 91) (= (get s (inc i)) 58) (string/find ":]" s i))
      (let [end (string/find ":]" s i)
            pred (or (tr-classes (string/slice s (+ i 2) end)) (inv/unsupported (string "the set " s)))]
        (for x 0 256 (when (pred x) (array/push out x)))
        (set i (+ end 2)))
      (let [[c w] (byte-at i)]
        (if (and (= (get s (+ i w)) 45) (< (+ i w 1) (length s)))
          (let [[hi w2] (byte-at (+ i w 1))]
            (when (< hi c) (inv/unsupported (string "the set " s)))
            (for x c (inc hi) (array/push out x))
            (set i (+ i w 1 w2)))
          (do (array/push out c) (+= i w))))))
  out)

(defn tr
  "`tr [-d] [-s] [-c] SET1 [SET2]`"
  [u]
  (def [o sets] (inv/parse-opts (u :args) {"d" :flag "s" :flag "c" :flag "C" :flag
                                           :long {"delete" "d" "squeeze-repeats" "s" "complement" "c"}}))
  (def complement (or (o "c") (o "C")))
  (cond
    (empty? sets) (inv/usage u "missing operand")
    (and (= 1 (length sets)) (not (o "d")) (not (o "s")))
    (inv/usage u (string "missing operand after " (files/quoted (sets 0))))
    (do
      (def a0 (tr-set (sets 0)))
      (def a (if complement (filter |(not (index-of $ a0)) (range 256)) a0))
      (def b (when (get sets 1) (tr-set (sets 1))))
      (def in-a (tabseq [x :in a] x true))
      (def map-to (when (and b (not (o "d")))
                    (tabseq [k :range [0 (length a)]] (a k) (get b k (last b)))))
      (def squeeze (tabseq [x :in (if (and b (not (o "d"))) b (if (o "d") (or b []) a))] x true))
      (def out @"")
      (var prev nil)
      (while (def chunk (io/read-chunk (u :in)))
        (buffer/clear out)
        (each c chunk
          (def x (cond
                   (and (o "d") (in-a c)) nil
                   (and map-to (in-a c)) (map-to c)
                   c))
          (when x
            (unless (and (o "s") (squeeze x) (= x prev))
              (buffer/push-byte out x))
            (set prev x)))
        (inv/out u out))
      0)))

(defn seq-cmd
  "`seq [-s SEPARATOR] [-w] [FIRST [INCREMENT]] LAST`, whole numbers only."
  [u]
  (var sep "\n") (var width false)
  (def nums @[])
  (var i 0)
  (def args (u :args))
  (while (< i (length args))
    (def a (args i))
    (cond
      (= a "-w") (set width true)
      (= a "--equal-width") (set width true)
      (= a "-s") (set sep (or (get args (++ i)) (inv/unsupported "-s without its value")))
      (string/has-prefix? "-s" a) (set sep (string/slice a 2))
      (peg/match ~(* (? "-") (some (range "09")) -1) a) (array/push nums (scan-number a))
      (inv/unsupported (string "the operand " a)))
    (++ i))
  (if (or (empty? nums) (> (length nums) 3))
    (inv/usage u "missing or extra operand")
    (do
      (def [from step to] (case (length nums) 1 [1 1 (nums 0)] 2 [(nums 0) 1 (nums 1)] [(nums 0) (nums 1) (nums 2)]))
      (when (= step 0) (inv/unsupported "a zero increment"))
      (def w (if width (max (length (string from)) (length (string to))) 0))
      (def out @"")
      (var x from)
      (var first true)
      (while (if (pos? step) (<= x to) (>= x to))
        (unless first (buffer/push out sep))
        (set first false)
        (buffer/push out (if (and width (neg? x)) (string/format (string "-%0" (dec w) "d") (- x)) (string/format (string "%0" w "d") x)))
        (when (> (length out) 65536) (inv/out u out) (buffer/clear out))
        (+= x step))
      (unless first (buffer/push out "\n"))
      (inv/out u out)
      0)))

(defn yes
  "`yes [TEXT...]`: TEXT (or y) on every line until its reader goes."
  [u]
  (def [o words] (inv/parse-opts (u :args) {}))
  (def line (string (if (empty? words) "y" (string/join words " ")) "\n"))
  (def chunk (string/repeat line (max 1 (math/floor (/ 8192 (length line))))))
  (forever (inv/out u chunk) (ev/sleep 0)))
