;; print.ss: the printer, as text: values are written as Chez's `write` writes them.
;;
;; `(%print value mode)` is the text of `value` in one of three modes:
;;
;; - 'write: Chez's `write`: a cell's result, `write`, `to-string`, the irritants of an error.
;;   `#t`, `"q\"\n"`, `#\a`, `(1 2 . 3)`, `#(1 2)`, `#vu8(1 255)`, `#<procedure car>`, numbers
;;   as Chez writes them (`1.0`, `1e21`, `0.0+2.0i`). A keyword (the symbol `#:name`, which a
;;   cell writes `name:`) is written `name:`.
;; - 'display: Chez's `display`: strings and characters as they are, the rest as 'write.
;; - 'debug: the form a hash's keys and values take inside `#<hashmap {...}>` (until the API's
;;   maps leave hashes): a symbol or list quoted (`'a`, `'(1 2)`), the rest as 'write.
;;
;; Extension point: `(%printer-extend! predicate writer)` registers a type the printer does
;; not know (a later prelude file's hash, say). For a value `predicate` accepts,
;; `(writer value mode recur)` returns its text in `mode`; `(recur inner mode)` is the text of
;; a value inside it (keeping the depth bound). Extensions are asked in the order they were
;; registered, before the built-in cases.
;;
;; `(%procedure-name! procedure text)` records a name for a procedure, which `function-name`
;; reads; names.ss records Steel's builtins once every file has loaded. A procedure is
;; written as Chez writes it.
;;
;; Shared and cyclic structure is not numbered (`#0=`): the printer stops at a depth bound
;; instead, printing `...` past 128 levels. `%print-brief` writes as Chez's condition text
;; does (print-level 3, print-length 6): `(...)` for a list (`#(...)` a vector) nested deeper
;; than three, and `...` for the items after a sixth.

(define %printer-extensions '())

(define (%printer-extend! predicate writer)
  (set! %printer-extensions (append %printer-extensions (list (cons predicate writer)))))

(define %procedure-names (make-eq-hashtable))

(define (%procedure-name! procedure text)
  (hashtable-set! %procedure-names procedure text))

(define %print-depth-limit 128)

(define (%print value mode)
  (%print-at value mode 1 #f #f))

;; `value` in `mode` with Chez's print-level 3 and print-length 6.
(define (%print-brief value mode)
  (%print-at value mode 1 3 6))

;; `value` at `depth` (1 at the top), with, when `levels` and `items` are numbers, at most
;; that many levels of lists and vectors and that many items of each.
(define (%print-at value mode depth levels items)
  (let ([recur (lambda (inner inner-mode)
                 (%print-at inner inner-mode (+ depth 1) levels items))])
    (cond
      [(and levels (> depth levels) (pair? value)) "(...)"]
      [(and levels (> depth levels) (vector? value)) "#(...)"]
      [(> depth %print-depth-limit) "..."]
      [else
       (let ([extension (find (lambda (entry) ((car entry) value)) %printer-extensions)])
         (if extension
             ((cdr extension) value mode recur)
             (%print-builtin value mode recur items)))])))

(define (%written-by writer value)
  (call-with-string-output-port (lambda (port) (writer value port))))

(define (%print-builtin value mode recur items)
  ;; The items of a list or vector, each in `item-mode`, `...` after the `items`-th, and the
  ;; tail after ` . ` when the list is improper.
  (define (sequence values tail item-mode)
    (let loop ([values values] [n 0] [acc '()])
      (let ([acc (if (null? acc) acc (cons " " acc))])
        (cond
          [(and items (pair? values) (= n items))
           (apply string-append (reverse (cons "..." acc)))]
          [(pair? values)
           (loop (cdr values) (+ n 1) (cons (recur (car values) item-mode) acc))]
          [(null? values)
           (apply string-append (reverse (if (null? acc) acc (cdr acc))))]
          [else
           (apply string-append
                  (reverse (cons (recur values item-mode) (cons ". " acc))))]))))
  (cond
    [(eq? mode 'debug)
     (cond
       [(symbol? value)
        (if (%keyword-name? (symbol->string value))
            (%symbol-text value 'write)
            (string-append "'" (%symbol-text value 'write)))]
       [(list? value) (string-append "'" (%print-builtin value 'write recur items))]
       [else (%print-builtin value 'write recur items)])]
    [(boolean? value) (if value "#t" "#f")]
    [(string? value) (if (eq? mode 'display) value (%written-by %chez-write value))]
    [(char? value) (if (eq? mode 'display) (string value) (%written-by %chez-write value))]
    [(symbol? value) (%symbol-text value mode)]
    [(null? value) "()"]
    [(pair? value) (string-append "(" (sequence value #f mode) ")")]
    [(vector? value) (string-append "#(" (sequence (vector->list value) #f mode) ")")]
    [(box? value) (string-append "#&" (recur (unbox value) mode))]
    [else (%written-by (if (eq? mode 'display) %chez-display %chez-write) value)]))

;; Whether a symbol's name is a keyword's: `#:` and a name after it.
(define (%keyword-name? name)
  (and (> (string-length name) 2) (char=? (string-ref name 0) #\#)
       (char=? (string-ref name 1) #\:)))

;; A symbol's text: a keyword (the symbol `#:name`, which a cell writes `name:`) as `name:`,
;; any other symbol as Chez writes (or displays) it. A keyword evaluates to itself, so it is
;; never quoted.
(define (%symbol-text symbol mode)
  (let ([name (symbol->string symbol)])
    (if (%keyword-name? name)
        (string-append (substring name 2 (string-length name)) ":")
        (%written-by (if (eq? mode 'display) %chez-display %chez-write) symbol))))

;; Two lower-case hex digits.
(define (%hex-byte byte)
  (let ([text (string-downcase (number->string byte 16))])
    (if (< byte 16) (string-append "0" text) text)))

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
