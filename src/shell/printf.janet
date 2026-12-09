# The built-in shell's text builtins' formats: echo's backslash escapes
# (echo -e, $'...', printf %b) and printf's format, reused until its
# arguments are spent, as bash's printf does.

(defn- shell-error [msg] (error @{:shell/error (string "bash: " msg)}))

(defn echo-escapes
  ```The string `s` with its backslash escapes replaced: [text stopped?], where
  stopped? says a \c ended the output there.```
  [s]
  (def out @"")
  (var i 0)
  (var stop false)
  (while (and (not stop) (< i (length s)))
    (def c (s i))
    (if (and (= c 92) (< (inc i) (length s)))
      (let [d (s (inc i))]
        (+= i 2)
        (case d
          110 (buffer/push out "\n") 116 (buffer/push out "\t") 114 (buffer/push out "\r")
          92 (buffer/push out "\\") 97 (buffer/push out "\a") 98 (buffer/push out "\b")
          101 (buffer/push out "\e") 102 (buffer/push out "\f") 118 (buffer/push out "\v")
          99 (set stop true)
          48 (let [m ((peg/match ~(<- (between 0 3 (range "07"))) s i) 0)]
               (+= i (length m)) (buffer/push-byte out (if (empty? m) 0 (scan-number m 8))))
          120 (let [m ((peg/match ~(<- (between 0 2 (range "09" "af" "AF"))) s i) 0)]
                (if (empty? m) (buffer/push out "\\x")
                  (do (+= i (length m)) (buffer/push-byte out (scan-number m 16)))))
          (buffer/push out "\\" (string/from-bytes d))))
      (do (buffer/push-byte out c) (++ i))))
  [(string out) stop])

(defn- shell-quote [s]
  (cond
    (= s "") "''"
    (peg/match ~(* (some (+ (range "az" "AZ" "09") (set "-_./=:,+@%"))) -1) s) s
    (string/join (map |(if (peg/match ~(+ (range "az" "AZ" "09") (set "-_./=:,+@%")) (string/from-bytes $))
                         (string/from-bytes $) (string "\\" (string/from-bytes $)))
                      s))))

(defn- number-arg [raw]
  (cond
    (or (nil? raw) (= raw "")) 0
    (or (string/has-prefix? "'" raw) (string/has-prefix? "\"" raw)) (get raw 1 0)
    (string/has-prefix? "0x" raw) (or (scan-number (string/slice raw 2) 16) (shell-error (string "printf: " raw ": invalid number")))
    (and (string/has-prefix? "0" raw) (peg/match ~(* "0" (some (range "07")) -1) raw)) (scan-number (string/slice raw 1) 8)
    (or (scan-number (string/trim raw)) (shell-error (string "printf: " raw ": invalid number")))))

(defn- pad
  "A conversion's text `body` padded to `width` as printf's `flags` say."
  [flags width numeric body]
  (def short (- (or (scan-number width) 0) (length body)))
  (cond
    (<= short 0) body
    (string/find "-" flags) (string body (string/repeat " " short))
    (and numeric (string/find "0" flags))
    (let [sign (if (index-of (get body 0) [45 43 32]) 1 0)]
      (string (string/slice body 0 sign) (string/repeat "0" short) (string/slice body sign)))
    (string (string/repeat " " short) body)))

(defn format
  "printf's output for format `fmt` and `args`."
  [fmt args]
  (def out @"")
  (var ai 0)
  (defn next-arg [] (def a (get args ai)) (++ ai) a)
  (var first-pass true)
  (var stopped false)
  (while (and (not stopped) (or first-pass (< ai (length args))))
    (def start-ai ai)
    (set first-pass false)
    (var i 0)
    (while (and (not stopped) (< i (length fmt)))
      (def c (fmt i))
      (cond
        (= c 92) (let [m (peg/match ~(* "\\" (<- (+ (between 1 3 (range "07")) (* "x" (between 0 2 (range "09" "af" "AF"))) 1))) fmt i)
                       esc (string "\\" (m 0))]
                   # A format's \NNN is octal without echo's leading 0.
                   (if (peg/match ~(* (some (range "07")) -1) (m 0))
                     (buffer/push-byte out (band 255 (scan-number (m 0) 8)))
                     (buffer/push out ((echo-escapes esc) 0)))
                   (+= i (length esc)))
        (and (= c 37) (= (get fmt (inc i)) 37)) (do (buffer/push out "%") (+= i 2))
        (= c 37)
        (let [m (peg/match ~(* "%" (<- (any (set "-+ #0"))) (<- (any (+ (range "09") "*"))) (? (* "." (<- (any (+ (range "09") "*"))))) (<- 1)) fmt i)
              _ (unless m (shell-error "printf: missing format character"))
              [flags width prec conv] (if (= 4 (length m)) m [(m 0) (m 1) nil (m 2)])
              text-len (+ 1 (length flags) (length width) (if prec (inc (length prec)) 0) 1)
              width (if (= width "*") (string (number-arg (next-arg))) width)
              prec (if (= prec "*") (string (number-arg (next-arg))) prec)
              # Janet's format takes short specs only, so the width is padded here.
              spec (string "%" (string/replace-all "0" "" (string/replace-all "-" "" flags)) (if prec (string "." prec) ""))
              raw (next-arg)]
          (buffer/push out
                       (pad flags width (not (index-of conv ["s" "b" "q" "c"])) (case conv
                         "s" (string/format (string spec "s") (or raw ""))
                         "b" (let [[t stop] (echo-escapes (or raw ""))]
                               (when stop (set stopped true))
                               (string/format (string spec "s") t))
                         "q" (string/format (string spec "s") (shell-quote (or raw "")))
                         "c" (string/slice (or raw "") 0 (min 1 (length (or raw ""))))
                         (let [n (number-arg raw)]
                           (case conv
                             "d" (string/format (string spec "d") (math/trunc n))
                             "i" (string/format (string spec "d") (math/trunc n))
                             "u" (string/format (string spec "d") (math/trunc n))
                             "x" (string/format (string spec "x") (math/trunc n))
                             "X" (string/format (string spec "X") (math/trunc n))
                             "o" (string/format (string spec "o") (math/trunc n))
                             "f" (string/format (string spec "f") n) "F" (string/format (string spec "f") n)
                             "e" (string/format (string spec "e") n) "E" (string/format (string spec "E") n)
                             "g" (string/format (string spec "g") n) "G" (string/format (string spec "G") n)
                             (shell-error (string "printf: `" conv "': invalid format character")))))))
          (+= i text-len))
        (do (buffer/push-byte out c) (++ i))))
    (when (= start-ai ai) (break)))
  (string out))
