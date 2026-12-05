;; json.ss: Steel's JSON (steel-core 0.8.3 src/values/json_vals.rs), as the kernel guards it
;; (src/kernel/scheme/limits.rs), and the kernel API's own JSON data.
;;
;; `string->jsexpr` reads JSON as `serde_json` reads it (the version in Cargo.lock, without its
;; `float_roundtrip` feature), with its error texts and their line and byte column: an object
;; is a hash with symbol keys (a later duplicate key winning), an array a list, a number a
;; float, null void. `%json-decode` reads it the same way into the kernel API's data (below),
;; which is what the host bridge reads replies with. `value->jsexpr-string` first refuses what
;; the kernel's JSON gate refuses (a value nested deeper than 128 levels, a float that is not
;; finite), then writes the value as `serde_json` does: compact, floats as `ryu` prints them,
;; strings escaped as `serde_json` escapes them, an object's keys in the hash's (or the alist's)
;; order. The host bridge relies on both, so they are exact, not approximate.
;;
;; The kernel API's data: a JSON object is an association list with symbol keys, in the order
;; the host sent its keys, `((path . "a.txt") (size . 12))` (a later duplicate key's value at
;; the first one's place), `{}` the empty list, and JSON null the symbol `null`. Written back,
;; a list is an object when it is not empty and each of its items is a field: a pair whose car
;; is a symbol, or a string with a value that is not a list (`("a" . 1)`). A key given twice is
;; written once, with its first value (the one `assq` finds). Any other list is an array, `'()`
;; too, and so is a vector; the symbol `null` is null, and a hash is still an object. So rows
;; that start with a string stay an array (`'(("a" 1))` is `[["a",1]]`), as JSON's own arrays
;; of arrays read back do, while rows that each start with a symbol are an object
;; (`'((a 1))` is `{"a":[1]}`): a vector writes those as an array.

;; ---------------------------------------------------------------------------------------------
;; Writing.

;; Whether a list is written as a JSON object: not empty, each item a pair whose car is a symbol,
;; or a string with a value that is not a list.
(define (%json-object? value)
  (and (pair? value)
       (let loop ([items value])
         (cond
           [(null? items) #t]
           [(and (pair? items) (pair? (car items))
                 (or (symbol? (caar items))
                     (and (string? (caar items))
                          (not (or (null? (cdar items)) (pair? (cdar items)))))))
            (loop (cdr items))]
           [else #f]))))

;; The kernel's gate (`Check::Data`): its texts, and the depth it counts. A list (the empty one
;; too), pair, immutable vector, hash or set is a level, an object's alist one level whose items
;; are its values, and an immutable vector (a Chez vector, vectors.ss) is written as an array. A mutable vector (`vector`, vectors.ss's `%mvec`) is not:
;; the gate passes over it and JSON cannot carry it. `vector?` here is still Chez's, which
;; answers only for the immutable one.
(define %json-depth 128)

(define (%json-container-items value)
  (cond
    [(%json-object? value) (map cdr value)]
    [(list? value) value]
    [(pair? value) (list (car value) (cdr value))]
    [(vector? value) (vector->list value)]
    [(%hash? value)
     (fold-right (lambda (entry acc) (cons (%hentry-key entry) (cons (%hentry-value entry) acc)))
                 '() (%hash-entries value))]
    [(%hashset? value) (map %hentry-key (%hash-entries (%hashset-map value)))]
    [else #f]))

(define (%json-nests-deeper? value levels)
  (let ([items (%json-container-items value)])
    (and items
         (or (= levels 0)
             (exists (lambda (item) (%json-nests-deeper? item (- levels 1))) items)))))

;; The walk the gate makes for floats: not into a pair that is not a list.
(define (%json-holds-non-finite? value)
  (cond
    [(flonum? value) (or (nan? value) (infinite? value))]
    [(or (list? value) (vector? value) (%hash? value) (%hashset? value))
     (exists %json-holds-non-finite? (%json-container-items value))]
    [else #f]))

(define (%json-gate value)
  (cond
    [(%json-nests-deeper? value %json-depth)
     (%raise-generic
                   (string-append "the value is nested deeper than "
                                  (number->string %json-depth)
                                  " levels, which JSON between the kernel and its host does not "
                                  "carry"))]
    [(%json-holds-non-finite? value)
     (%raise-generic
                   (string-append "the value holds a number that is not finite (an infinity or "
                                  "not-a-number), which JSON between the kernel and its host "
                                  "does not carry"))]
    [else #t]))

(define %json-min-int (- (expt 2 63)))
(define %json-max-int (- (expt 2 63) 1))

(define (%json-not-serializable value)
  (%raise-type #f "~s is not serializable as JSON" value))

;; `serde_json`'s escapes: the quote, the backslash, five controls by letter, every other
;; control as `\u00xx`.
(define (%json-write-string text port)
  (put-char port #\")
  (string-for-each
    (lambda (c)
      (let ([n (char->integer c)])
        (cond
          [(char=? c #\") (put-string port "\\\"")]
          [(char=? c #\\) (put-string port "\\\\")]
          [(= n 8) (put-string port "\\b")]
          [(= n 12) (put-string port "\\f")]
          [(= n 10) (put-string port "\\n")]
          [(= n 13) (put-string port "\\r")]
          [(= n 9) (put-string port "\\t")]
          [(< n #x20)
           (put-string port "\\u00")
           (put-string port (string-downcase (%hex-byte n)))]
          [else (put-char port c)])))
    text)
  (put-char port #\"))

;; A float's shortest digits (no leading or trailing zeros) and where its point goes:
;; x = 0.digits * 10^place. Zero has no digits.
(define (%float-digits x)
  (let* ([text (number->string (abs x))]
         [text (let ([bar (%string-index text #\|)]) (if bar (substring text 0 bar) text))]
         [e (%string-index text #\e)]
         [mantissa (if e (substring text 0 e) text)]
         [exponent (if e (string->number (substring text (+ e 1) (string-length text))) 0)]
         [point (%string-index mantissa #\.)]
         [whole (if point (substring mantissa 0 point) mantissa)]
         [fraction (if point (substring mantissa (+ point 1) (string-length mantissa)) "")]
         [digits (string-append whole fraction)]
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
                       (substring digits 0 end)))])
    (%chez-values digits place)))

;; A finite float as `serde_json` writes it (the `zmij` crate): with its leading digit's
;; exponent from -5 to 15 as a decimal (`1.0`, `0.000015`, `1000000000000000.0`), else as
;; `1e+16`, `1.5e-7`.
(define (%json-float x)
  (let-values ([(digits place) (%float-digits x)])
    (let ([sign (if (or (negative? x) (eqv? x -0.0)) "-" "")]
          [length (string-length digits)]
          [exponent (- place 1)])
      (string-append
        sign
        (cond
          [(= length 0) "0.0"]
          [(<= -5 exponent 15)
           (cond
             [(<= (- length 1) exponent)
              (string-append digits (make-string (- place length) #\0) ".0")]
             [(<= 0 exponent)
              (string-append (substring digits 0 place) "." (substring digits place length))]
             [else (string-append "0." (make-string (- place) #\0) digits)])]
          [else
           (string-append (substring digits 0 1)
                          (if (= length 1) "" (string-append "." (substring digits 1 length)))
                          (if (negative? exponent) "e-" "e+")
                          (number->string (abs exponent)))])))))

;; An object's fields, `(key . value)` each, in order: one field per key text (a symbol and a
;; string of the same text are one key), where the text first came, with the `kept` value: the
;; 'first (an alist's, as `assq` finds it) or the 'last (a hash's).
(define (%json-write-object entries kept port)
  (let* ([seen (make-hashtable string-hash string=?)]
         [fields
          (fold-left
            (lambda (fields entry)
              (let ([key (car entry)])
                (unless (or (string? key) (symbol? key))
                  (%raise-type #f "~s is not a string or symbol key" key))
                (let* ([text (if (symbol? key) (symbol->string key) key)]
                       [field (hashtable-ref seen text #f)])
                  (cond
                    [(not field)
                     (let ([field (cons text (%json-written (cdr entry)))])
                       (hashtable-set! seen text field)
                       (cons field fields))]
                    [(eq? kept 'last) (set-cdr! field (%json-written (cdr entry))) fields]
                    [else fields]))))
            '() entries)]
         [fields (reverse fields)])
    (put-char port #\{)
    (let loop ([fields fields] [first #t])
      (unless (null? fields)
        (unless first (put-char port #\,))
        (%json-write-string (caar fields) port)
        (put-char port #\:)
        (put-string port (cdar fields))
        (loop (cdr fields) #f)))
    (put-char port #\})))

(define (%json-write value port)
  (cond
    [(eq? value #t) (put-string port "true")]
    [(eq? value #f) (put-string port "false")]
    [(flonum? value) (put-string port (%json-float value))]
    [(and (integer? value) (exact? value) (<= %json-min-int value %json-max-int))
     (put-string port (number->string value))]
    [(char? value) (%json-write-string (string value) port)]
    [(string? value) (%json-write-string value port)]
    [(eq? value 'null) (put-string port "null")]
    [(symbol? value) (%json-write-string (symbol->string value) port)]
    [(%void? value) (put-string port "null")]
    [(%json-object? value) (%json-write-object value 'first port)]
    [(or (list? value) (vector? value) (%hashset? value))
     (put-char port #\[)
     (let loop ([items (%json-container-items value)] [first #t])
       (unless (null? items)
         (unless first (put-char port #\,))
         (%json-write (car items) port)
         (loop (cdr items) #f)))
     (put-char port #\])]
    [(%hash? value)
     (%json-write-object
       (map (lambda (entry) (cons (%hentry-key entry) (%hentry-value entry))) (%hash-entries value))
       'last port)]
    [(and (procedure? value)
          (let ([name (hashtable-ref %procedure-names value #f)])
            (and name
                 (or (string=? name "#<function>")
                     (and (> (string-length name) 11)
                          (string=? (substring name 0 11) "#<function:"))))))
     (%json-not-serializable value)]
    [else (%json-not-serializable value)]))

(define (%json-written value)
  (call-with-string-output-port (lambda (port) (%json-write value port))))

(define (value->jsexpr-string value)
  (%json-gate value)
  (%json-written value))

;; ---------------------------------------------------------------------------------------------
;; The kernel's own reads and writes of API data. An object is an alist (`%json-object?`), or a
;; hash a cell built, which the API still takes in its place.

(define (%object? value) (or (%hash? value) (%json-object? value)))

;; An object's fields as an alist: a hash's in its order, an alist itself.
(define (%object-fields object)
  (if (%hash? object)
      (map (lambda (entry) (cons (%hentry-key entry) (%hentry-value entry))) (%hash-entries object))
      object))

;; An alist of `key value ...`, in that order: an object the kernel builds.
(define (%object . arguments)
  (let loop ([arguments arguments] [fields '()])
    (cond
      [(null? arguments) (reverse fields)]
      [(null? (cdr arguments)) (%raise-type '%object "~s has no value after it" (car arguments))]
      [else (loop (cddr arguments) (cons (cons (car arguments) (cadr arguments)) fields))])))

;; The `(key . value)` pair of the field `key` (a symbol) names, a string of its text naming it
;; too, or #f. An alist's items that are not pairs are passed over.
(define (%field-entry object key)
  (cond
    [(%hash? object)
     (let ([entry (or (%hash-lookup object key) (%hash-lookup object (symbol->string key)))])
       (and entry (cons (%hentry-key entry) (%hentry-value entry))))]
    [(list? object)
     (let ([text (symbol->string key)])
       (find (lambda (item)
               (and (pair? item)
                    (or (eq? (car item) key)
                        (and (string? (car item)) (string=? (car item) text)))))
             object))]
    [else (%raise-type #f "~s is not an alist" object)]))

;; The value of the field `key` names in `object`; without it `default`, or with no default the
;; error naming the key, so a missing field never reads as #f.
(define %field
  (case-lambda
    [(object key)
     (let ([entry (%field-entry object key)])
       (if entry
           (cdr entry)
           (%raise-generic #f "key ~s not found in ~s" key object)))]
    [(object key default)
     (let ([entry (%field-entry object key)])
       (if entry (cdr entry) default))]))

;; `object` with the field `key` set to `value`: a hash's set, an alist's pair replaced where it
;; is or added at its end.
(define (%field-set object key value)
  (cond
    [(%hash? object) (%hash-set object key value)]
    [(%field-entry object key)
     => (lambda (entry)
          (map (lambda (item) (if (eq? item entry) (cons key value) item)) object))]
    [else (append object (list (cons key value)))]))

;; `object` without the field `key`.
(define (%field-remove object key)
  (if (%hash? object)
      (%hash-delete object key)
      (let ([text (symbol->string key)])
        (filter (lambda (item)
                  (not (and (pair? item)
                            (or (eq? (car item) key)
                                (and (string? (car item)) (string=? (car item) text))))))
                object))))

;; ---------------------------------------------------------------------------------------------
;; Reading.

;; `serde_json`'s powers of ten, 1e0 to 1e308.
(define %json-pow10
  (let ([table (make-vector 309)])
    (let loop ([k 0])
      (when (< k 309)
        (vector-set! table k (inexact (expt 10 k)))
        (loop (+ k 1))))
    table))

(define %json-u64-tenth (quotient (- (expt 2 64) 1) 10))
(define %json-u64-last (remainder (- (expt 2 64) 1) 10))
(define %json-i32-max (- (expt 2 31) 1))
(define %json-i32-min (- (expt 2 31)))

(define (%json-utf8-length c)
  (let ([n (char->integer c)])
    (cond [(< n #x80) 1] [(< n #x800) 2] [(< n #x10000) 3] [else 4])))

(define (string->jsexpr text)
  (unless (string? text)
    (%raise-type 'string->jsexpr "~s is not a string" text))
  (%json-read text 'hash))

;; `text` as the kernel API's data: objects as alists, null as the symbol `null`.
(define (%json-decode text) (%json-read text 'alist))

;; `text` read with its objects in `shape`: 'hash (Steel's, null void) or 'alist (the kernel
;; API's, null the symbol `null`).
(define (%json-read text shape)
  (define n (string-length text))
  ;; The index of the next character.
  (define i 0)
  (define remaining-depth 128)

  (define (byte-offset index)
    (let loop ([k 0] [bytes 0])
      (if (= k index) bytes (loop (+ k 1) (+ bytes (%json-utf8-length (string-ref text k)))))))

  (define (total-bytes) (byte-offset n))

  ;; `serde_json`'s position of a byte index: its line, and its column in bytes.
  (define (fail code byte)
    (let loop ([k 0] [bytes 0] [line 1] [line-start 0])
      (if (and (< k n) (< bytes byte))
          (let ([c (string-ref text k)] [next (+ bytes (%json-utf8-length (string-ref text k)))])
            (if (char=? c #\newline)
                (loop (+ k 1) next (+ line 1) next)
                (loop (+ k 1) next line line-start)))
          (%raise-text
                        (string-append "string->jsexpr: " code " at line "
                                       (number->string line) " column "
                                       (number->string (- byte line-start)))))))

  ;; `error`: at the position of what was last read. `peek-error`: of what is next.
  (define (error-here code) (fail code (byte-offset i)))
  (define (peek-error code) (fail code (min (total-bytes) (+ (byte-offset i) 1))))

  (define (peek) (and (< i n) (string-ref text i)))
  (define (eat!) (set! i (+ i 1)))
  (define (next!) (let ([c (peek)]) (when c (eat!)) c))

  (define (whitespace)
    (let ([c (peek)])
      (if (and c (memv c '(#\space #\newline #\tab #\return)))
          (begin (eat!) (whitespace))
          c)))

  (define (digit? c) (and c (char<=? #\0 c #\9)))
  (define (digit c) (- (char->integer c) 48))
  (define (overflows? significand d)
    (and (>= significand %json-u64-tenth)
         (or (> significand %json-u64-tenth) (> d %json-u64-last))))

  (define (from-parts positive significand exponent)
    (let loop ([f (inexact significand)] [exponent exponent])
      (let ([index (abs exponent)])
        (if (<= index 308)
            (let ([pow (vector-ref %json-pow10 index)])
              (if (>= exponent 0)
                  (let ([f (* f pow)])
                    (if (infinite? f)
                        (error-here "number out of range")
                        (if positive f (* -1.0 f))))
                  (let ([f (/ f pow)]) (if positive f (* -1.0 f)))))
            (cond
              [(= f 0.0) (if positive f (* -1.0 f))]
              [(>= exponent 0) (error-here "number out of range")]
              [else (loop (/ f 1e308) (+ exponent 308))])))))

  (define (exponent-part positive significand starting)
    (eat!)
    (let ([positive-exp (case (peek)
                          [(#\+) (eat!) #t]
                          [(#\-) (eat!) #f]
                          [else #t])])
      (let ([c (next!)])
        (cond
          [(not c) (error-here "EOF while parsing a value")]
          [(not (digit? c)) (error-here "invalid number")]
          [else
           (let loop ([exp (digit c)])
             (let ([c (peek)])
               (if (digit? c)
                   (begin
                     (eat!)
                     (let ([exp* (+ (* exp 10) (digit c))])
                       (if (> exp* %json-i32-max)
                           (if (and (not (= significand 0)) positive-exp)
                               (error-here "number out of range")
                               (begin
                                 (let skip () (when (digit? (peek)) (eat!) (skip)))
                                 (if positive 0.0 -0.0)))
                           (loop exp*))))
                   (from-parts positive significand
                               (max %json-i32-min
                                    (min %json-i32-max
                                         (if positive-exp (+ starting exp) (- starting exp))))))))]))))

  (define (decimal-part positive significand before)
    (eat!)
    (let loop ([significand significand] [after 0])
      (let ([c (peek)])
        (cond
          [(and (digit? c) (overflows? significand (digit c)))
           (let skip () (when (digit? (peek)) (eat!) (skip)))
           (if (memv (peek) '(#\e #\E))
               (exponent-part positive significand (+ before after))
               (from-parts positive significand (+ before after)))]
          [(digit? c) (eat!) (loop (+ (* significand 10) (digit c)) (- after 1))]
          [(= after 0)
           (if c (peek-error "invalid number") (peek-error "EOF while parsing a value"))]
          [(memv c '(#\e #\E)) (exponent-part positive significand (+ before after))]
          [else (from-parts positive significand (+ before after))]))))

  (define (number-part positive significand)
    (case (peek)
      [(#\.) (decimal-part positive significand 0)]
      [(#\e #\E) (exponent-part positive significand 0)]
      [else (if positive (inexact significand) (* -1.0 (inexact significand)))]))

  (define (long-integer positive significand)
    (let loop ([exponent 0])
      (let ([c (peek)])
        (cond
          [(digit? c) (eat!) (loop (+ exponent 1))]
          [(eqv? c #\.) (decimal-part positive significand exponent)]
          [(memv c '(#\e #\E)) (exponent-part positive significand exponent)]
          [else (from-parts positive significand exponent)]))))

  (define (integer positive)
    (let ([c (next!)])
      (cond
        [(not c) (error-here "EOF while parsing a value")]
        [(char=? c #\0)
         (if (digit? (peek)) (peek-error "invalid number") (number-part positive 0))]
        [(digit? c)
         (let loop ([significand (digit c)])
           (let ([c (peek)])
             (cond
               [(and (digit? c) (overflows? significand (digit c))) (long-integer positive significand)]
               [(digit? c) (eat!) (loop (+ (* significand 10) (digit c)))]
               [else (number-part positive significand)])))]
        [else (error-here "invalid number")])))

  (define (ident rest value)
    (for-each (lambda (expected)
                (let ([c (next!)])
                  (cond
                    [(not c) (error-here "EOF while parsing a value")]
                    [(not (char=? c expected)) (error-here "expected ident")])))
              rest)
    value)

  ;; Four hex digits as `serde_json` reads them: four bytes, or the end of the text.
  (define (hex4)
    (let loop ([k i] [bytes 0])
      (if (and (< k n) (< bytes 4))
          (loop (+ k 1) (+ bytes (%json-utf8-length (string-ref text k))))
          (cond
            [(< bytes 4) (fail "EOF while parsing a string" (total-bytes))]
            [(and (= bytes 4) (= k (+ i 4))
                  (for-all (lambda (c) (string->number (string c) 16))
                           (string->list (substring text i k))))
             (set! i k)
             (string->number (substring text (- k 4) k) 16)]
            [else (fail "invalid escape" (+ (byte-offset i) 4))]))))

  (define (string-part)
    (let ([out (open-output-string)])
      (let loop ([start i])
        (let scan ()
          (let ([c (peek)])
            (when (and c (not (char=? c #\")) (not (char=? c #\\)) (>= (char->integer c) #x20))
              (eat!)
              (scan))))
        (put-string out (substring text start i))
        (let ([c (peek)])
          (cond
            [(not c) (fail "EOF while parsing a string" (total-bytes))]
            [(char=? c #\")
             (eat!)
             (get-output-string out)]
            [(char=? c #\\)
             (eat!)
             (let ([e (next!)])
               (case e
                 [(#\") (put-char out #\")]
                 [(#\\) (put-char out #\\)]
                 [(#\/) (put-char out #\/)]
                 [(#\b) (put-char out (integer->char 8))]
                 [(#\f) (put-char out (integer->char 12))]
                 [(#\n) (put-char out #\newline)]
                 [(#\r) (put-char out #\return)]
                 [(#\t) (put-char out #\tab)]
                 [(#\u) (put-char out (integer->char (unicode-escape)))]
                 [else
                  (if e
                      (fail "invalid escape" (byte-offset i))
                      (fail "EOF while parsing a string" (total-bytes)))]))
             (loop i)]
            [else
             (eat!)
             (error-here "control character (\\u0000-\\u001F) found while parsing a string")])))))

  (define (unicode-escape)
    (let ([first (hex4)])
      (cond
        [(<= #xDC00 first #xDFFF) (error-here "lone leading surrogate in hex escape")]
        [(not (<= #xD800 first #xDBFF)) first]
        [else
         (let ([c (peek)])
           (cond
             [(not c) (error-here "EOF while parsing a string")]
             [(not (char=? c #\\))
              (fail "unexpected end of hex escape" (+ (byte-offset i) 1))]
             [else
              (eat!)
              (let ([c (peek)])
                (cond
                  [(not c) (error-here "EOF while parsing a string")]
                  [(not (char=? c #\u))
                   (fail "unexpected end of hex escape" (+ (byte-offset i) 1))]
                  [else
                   (eat!)
                   (let ([second (hex4)])
                     (if (<= #xDC00 second #xDFFF)
                         (+ #x10000 (bitwise-arithmetic-shift-left (- first #xD800) 10)
                            (- second #xDC00))
                         (error-here "lone leading surrogate in hex escape")))]))]))])))

  (define (nested parse-body)
    (set! remaining-depth (- remaining-depth 1))
    (when (= remaining-depth 0) (peek-error "recursion limit exceeded"))
    (eat!)
    (let ([value (parse-body)])
      (set! remaining-depth (+ remaining-depth 1))
      (eat!)
      value))

  (define (array)
    (let loop ([items '()] [first #t])
      (let ([c (whitespace)])
        (cond
          [(not c) (peek-error "EOF while parsing a list")]
          [(char=? c #\]) (reverse items)]
          [first (loop (cons (value) items) #f)]
          [(char=? c #\,)
           (eat!)
           (let ([c (whitespace)])
             (cond
               [(not c) (peek-error "EOF while parsing a value")]
               [(char=? c #\]) (peek-error "trailing comma")]
               [else (loop (cons (value) items) #f)]))]
          [else (peek-error "expected `,` or `]`")]))))

  ;; An alist's fields are gathered newest first, each key's pair found again by its symbol, so
  ;; a later duplicate key's value replaces the first one's in its place.
  (define (object)
    (let ([fields (make-eq-hashtable)])
      (let loop ([table (if (eq? shape 'hash) %empty-hash '())] [first #t])
        (let ([c (whitespace)])
          (define (field)
            (eat!)
            (let ([key (string->symbol (string-part))])
              (let ([c (whitespace)])
                (cond
                  [(not c) (peek-error "EOF while parsing an object")]
                  [(char=? c #\:) (eat!)]
                  [else (peek-error "expected `:`")]))
              (let ([item (value)])
                (loop (cond
                        [(eq? shape 'hash) (%hash-set table key item)]
                        [(hashtable-ref fields key #f)
                         => (lambda (pair) (set-cdr! pair item) table)]
                        [else
                         (let ([pair (cons key item)])
                           (hashtable-set! fields key pair)
                           (cons pair table))])
                      #f))))
          (cond
            [(not c) (peek-error "EOF while parsing an object")]
            [(char=? c #\}) (if (eq? shape 'hash) table (reverse table))]
            [first (if (char=? c #\") (field) (peek-error "key must be a string"))]
            [(char=? c #\,)
             (eat!)
             (let ([c (whitespace)])
               (cond
                 [(not c) (peek-error "EOF while parsing a value")]
                 [(char=? c #\") (field)]
                 [(char=? c #\}) (peek-error "trailing comma")]
                 [else (peek-error "key must be a string")]))]
            [else (peek-error "expected `,` or `}`")])))))

  (define (value)
    (let ([c (whitespace)])
      (cond
        [(not c) (peek-error "EOF while parsing a value")]
        [(char=? c #\n) (eat!) (ident '(#\u #\l #\l) (if (eq? shape 'hash) %void 'null))]
        [(char=? c #\t) (eat!) (ident '(#\r #\u #\e) #t)]
        [(char=? c #\f) (eat!) (ident '(#\a #\l #\s #\e) #f)]
        [(char=? c #\-) (eat!) (integer #f)]
        [(digit? c) (integer #t)]
        [(char=? c #\") (eat!) (string-part)]
        [(char=? c #\[) (nested array)]
        [(char=? c #\{) (nested object)]
        [else (peek-error "expected value")])))

  (let ([result (value)])
    (when (whitespace) (peek-error "trailing characters"))
    result))
