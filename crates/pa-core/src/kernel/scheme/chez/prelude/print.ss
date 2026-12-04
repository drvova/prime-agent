;; print.ss: Steel's printer (steel-core 0.8.3 src/rvals/cycles.rs and
;; steel-core 0.8.3 src/scheme/print.scm), as text.
;;
;; `(%print value mode)` is the text of `value` in one of three modes:
;;
;; - 'write: Steel's `Display` of a value (`SteelVal::to_string`): a cell's result, `write`,
;;   `to-string`, the irritants of `error`. Strings quoted with Rust's escapes, `#true`,
;;   `#\a`, `(1 . (2 . 3))` for an improper list, a hash as `#<hashmap {...}>`.
;; - 'display: Steel's `display` (print.scm's `#%top-level-display`): strings and characters
;;   as they are, `(1 2 . 3)`, a hash as `#hash((k . v) ...)`.
;; - 'debug: Steel's `Debug` (the form a hash's keys and values take inside
;;   `#<hashmap {...}>`): a symbol, list or immutable vector quoted (`'a`, `'(1 2)`, `'#(1)`),
;;   the rest as 'write.
;;
;; Extension point: `(%printer-extend! predicate writer)` registers a type the printer does
;; not know (a later prelude file's hash, say). For a value `predicate` accepts,
;; `(writer value mode recur)` returns its text in `mode`; `(recur inner mode)` is the text of
;; a value inside it (keeping the depth bound). Extensions are asked in the order they were
;; registered, before the built-in cases.
;;
;; Procedures print as Steel names them: a builtin as `#<function:car>` (or `#<function>`),
;; anything else as `#<bytecode-closure>`. `(%procedure-name! procedure text)` records how a
;; procedure prints; names.ss records Steel's builtins once every file has loaded.
;;
;; Steel numbers its shared and cyclic structure (`#0=`); this printer does not: it stops
;; at Steel's depth bound instead, printing `...` past 128 levels.

(define %printer-extensions '())

(define (%printer-extend! predicate writer)
  (set! %printer-extensions (append %printer-extensions (list (cons predicate writer)))))

(define %procedure-names (make-eq-hashtable))

(define (%procedure-name! procedure text)
  (hashtable-set! %procedure-names procedure text))

(define %print-depth-limit 128)

(define (%print value mode)
  (%print-at value mode 1))

(define (%print-at value mode depth)
  (if (> depth %print-depth-limit)
      "..."
      (let ([recur (lambda (inner inner-mode) (%print-at inner inner-mode (+ depth 1)))])
        (let ([extension (find (lambda (entry) ((car entry) value)) %printer-extensions)])
          (if extension
              ((cdr extension) value mode recur)
              (%print-builtin value mode recur))))))

(define (%print-builtin value mode recur)
  (define (items values item-mode)
    (let loop ([values values] [acc '()])
      (if (null? values)
          (apply string-append (reverse acc))
          (loop (cdr values)
                (cons (recur (car values) item-mode)
                      (if (null? acc) acc (cons " " acc)))))))
  (cond
    [(eq? mode 'debug)
     (cond
       [(symbol? value)
        (if (%keyword-name? (symbol->string value))
            (%symbol-text value)
            (string-append "'" (symbol->string value)))]
       [(list? value) (string-append "'" (%print-builtin value 'write recur))]
       ;; A Chez vector is Steel's immutable vector, which Steel quotes too (`'#(1 2)`).
       [(vector? value) (string-append "'" (%print-builtin value 'write recur))]
       [else (%print-builtin value 'write recur)])]
    [(boolean? value) (if value "#true" "#false")]
    [(number? value) (%number->string value)]
    [(string? value) (if (eq? mode 'write) (%string-literal value) value)]
    [(char? value) (if (eq? mode 'write) (%char-literal value) (string value))]
    [(symbol? value) (%symbol-text value)]
    [(null? value) "()"]
    [(list? value) (string-append "(" (items value mode) ")")]
    [(pair? value)
     (if (eq? mode 'write)
         (string-append "(" (recur (car value) mode) " . " (recur (cdr value) mode) ")")
         ;; print.scm's `emit-pair`: the items, then ` . ` and the last tail.
         (let loop ([pair value] [acc (list "(")])
           (let ([acc (cons (recur (car pair) mode) acc)])
             (if (pair? (cdr pair))
                 (loop (cdr pair) (cons " " acc))
                 (apply string-append
                        (reverse (cons ")" (cons (recur (cdr pair) mode) (cons " . " acc)))))))))]
    [(vector? value) (string-append "#(" (items (vector->list value) mode) ")")]
    [(bytevector? value)
     (string-append
       "#u8("
       (let loop ([bytes (bytevector->u8-list value)] [acc '()])
         (if (null? bytes)
             (apply string-append (reverse acc))
             (loop (cdr bytes)
                   (cons (string-append "#x" (%hex-byte (car bytes)))
                         (if (null? acc) acc (cons " " acc))))))
       ")")]
    [(%void? value) "#<void>"]
    [(procedure? value) (or (hashtable-ref %procedure-names value #f) "#<bytecode-closure>")]
    ;; A box shows its content as written, whatever the mode (Steel's `'#&{}`).
    [(box? value) (string-append "'#&" (recur (unbox value) 'write))]
    [(eof-object? value) "#<eof>"]
    [else (call-with-string-output-port (lambda (port) (%chez-write value port)))]))

;; Whether a symbol's name is a keyword's: `#:` and a name after it.
(define (%keyword-name? name)
  (and (> (string-length name) 2) (char=? (string-ref name 0) #\#)
       (char=? (string-ref name 1) #\:)))

;; A symbol's text: a keyword (the symbol `#:name`, which a cell writes `name:`) as `name:`,
;; any other symbol its name. A keyword evaluates to itself, so it is never quoted.
(define (%symbol-text symbol)
  (let ([name (symbol->string symbol)])
    (if (%keyword-name? name)
        (string-append (substring name 2 (string-length name)) ":")
        name)))

;; Two upper-case hex digits.
(define (%hex-byte byte)
  (let ([text (number->string byte 16)])
    (if (< byte 16) (string-append "0" text) text)))

;; Rust's `{:?}` of a string: the escapes Steel shows a string's result with. A character is
;; escaped as `\u{hex}` when Rust does not print it as it is: controls, and (approximating
;; Rust's tables) the Unicode format, separator and combining-mark ranges below.
(define (%string-literal text)
  (call-with-string-output-port
    (lambda (port)
      (put-char port #\")
      (string-for-each
        (lambda (c)
          (cond
            [(char=? c #\") (put-string port "\\\"")]
            [(char=? c #\\) (put-string port "\\\\")]
            [(char=? c #\newline) (put-string port "\\n")]
            [(char=? c #\return) (put-string port "\\r")]
            [(char=? c #\tab) (put-string port "\\t")]
            [(char=? c #\nul) (put-string port "\\0")]
            [(%escaped-char? c)
             (put-string port "\\u{")
             (put-string port (string-downcase (number->string (char->integer c) 16)))
             (put-string port "}")]
            [else (put-char port c)]))
        text)
      (put-char port #\"))))

(define (%escaped-char? c)
  (let ([n (char->integer c)])
    (or (< n #x20)
        (<= #x7f n #xa0)
        (= n #xad)
        (<= #x300 n #x36f)
        (<= #x483 n #x489)
        (<= #x591 n #x5bd)
        (<= #x610 n #x61a)
        (<= #x1ab0 n #x1aff)
        (<= #x1dc0 n #x1dff)
        (<= #x2000 n #x200f)
        (<= #x2028 n #x202f)
        (<= #x205f n #x206f)
        (<= #x20d0 n #x20ff)
        (= n #x3000)
        (<= #xd800 n #xdfff)
        (<= #xfe00 n #xfe0f)
        (<= #xfe20 n #xfe2f)
        (= n #xfeff)
        (<= #xfff9 n #xfffb)
        (<= #xe0000 n #xe0fff))))

;; Steel's written character: a name for five, `#\uNNNN` for one Rust escapes, else itself.
(define (%char-literal c)
  (cond
    [(char=? c #\space) "#\\space"]
    [(char=? c #\nul) "#\\null"]
    [(char=? c #\tab) "#\\tab"]
    [(char=? c #\newline) "#\\newline"]
    [(char=? c #\return) "#\\return"]
    [(%escaped-char? c)
     (let ([hex (string-downcase (number->string (char->integer c) 16))])
       (string-append "#\\u" (make-string (max 0 (- 4 (string-length hex))) #\0) hex))]
    [else (string #\# #\\ c)]))

;; A number as Steel prints it: integers and ratios as Chez does, a float as Rust's `{:?}`
;; (`1.0`, `0.1`, `1e21`, `1e-5`: scientific below 1e-4 and from 1e16), `+nan.0`, `+inf.0`,
;; `-inf.0`, and a complex number as `re+imi` with its parts so printed.
(define (%number->string n)
  (cond
    [(exact? n)
     (if (real? n)
         (number->string n)
         (%complex->string (real-part n) (imag-part n)))]
    [(real? n) (%float->string n)]
    [else (%complex->string (real-part n) (imag-part n))]))

(define (%complex->string re im)
  (if (negative? im)
      (string-append (%number->string re) "-" (%number->string (- im)) "i")
      (string-append (%number->string re) "+" (%number->string im) "i")))

(define (%float->string x)
  (cond
    [(nan? x) "+nan.0"]
    [(infinite? x) (if (positive? x) "+inf.0" "-inf.0")]
    [else
     ;; Chez prints the shortest digits that read back as x, as Rust does: take them and
     ;; place the point as Rust would.
     (let* ([text (number->string x)]
            [text (let ([bar (%string-index text #\|)]) (if bar (substring text 0 bar) text))]
            [negative (char=? (string-ref text 0) #\-)]
            [text (if negative (substring text 1 (string-length text)) text)]
            [e (%string-index text #\e)]
            [mantissa (if e (substring text 0 e) text)]
            [exponent (if e (string->number (substring text (+ e 1) (string-length text))) 0)]
            [point (%string-index mantissa #\.)]
            [whole (if point (substring mantissa 0 point) mantissa)]
            [fraction (if point (substring mantissa (+ point 1) (string-length mantissa)) "")]
            [digits (string-append whole fraction)]
            ;; x = 0.digits * 10^place, before the leading zeros are dropped.
            [place (+ (string-length whole) exponent)]
            [leading (let loop ([i 0])
                       (if (and (< i (string-length digits)) (char=? (string-ref digits i) #\0))
                           (loop (+ i 1))
                           i))]
            [digits (substring digits leading (string-length digits))]
            [place (- place leading)]
            [digits (let loop ([end (string-length digits)])
                      (if (and (> end 0) (char=? (string-ref digits (- end 1)) #\0))
                          (loop (- end 1))
                          (substring digits 0 end)))]
            [sign (if negative "-" "")])
       (cond
         [(string=? digits "") (string-append sign "0.0")]
         [(or (< (- place 1) -4) (>= (- place 1) 16))
          (string-append
            sign
            (substring digits 0 1)
            (if (> (string-length digits) 1)
                (string-append "." (substring digits 1 (string-length digits)))
                "")
            "e"
            (number->string (- place 1)))]
         [(<= place 0)
          (string-append sign "0." (make-string (- place) #\0) digits)]
         [(>= place (string-length digits))
          (string-append sign digits (make-string (- place (string-length digits)) #\0) ".0")]
         [else
          (string-append sign (substring digits 0 place) "."
                         (substring digits place (string-length digits)))]))]))

(define (%string-index text char)
  (let loop ([i 0])
    (cond
      [(= i (string-length text)) #f]
      [(char=? (string-ref text i) char) i]
      [else (loop (+ i 1))])))

;; Steel's output procedures, on the cell's current output port unless given one.
(define %display
  (case-lambda
    [(value) (put-string (current-output-port) (%print value 'display))]
    [(value port) (put-string port (%print value 'display))]))

(define display %display)

(define write
  (case-lambda
    [(value) (put-string (current-output-port) (%print value 'write))]
    [(value port) (put-string port (%print value 'write))]))

;; Steel's `displayln`: one value and a newline, or each of several followed by a space.
(define (displayln . values)
  (if (and (pair? values) (null? (cdr values)))
      (%display (car values))
      (for-each (lambda (value) (%display value) (%display " ")) values))
  (newline))

(define simple-display %display)

;; `to-string`: each value written, without the quotes around it (Rust's `trim_matches('"')`
;; strips every leading and trailing quote), joined by spaces.
(define (to-string . values)
  (let loop ([values values] [acc '()])
    (if (null? values)
        (apply string-append (reverse acc))
        (loop (cdr values)
              (cons (%trim-quotes (%print (car values) 'write))
                    (if (null? acc) acc (cons " " acc)))))))

(define (%trim-quotes text)
  (let* ([end (string-length text)]
         [start (let loop ([i 0])
                  (if (and (< i end) (char=? (string-ref text i) #\")) (loop (+ i 1)) i))]
         [end (let loop ([i end])
                (if (and (> i start) (char=? (string-ref text (- i 1)) #\")) (loop (- i 1)) i))])
    (substring text start end)))
