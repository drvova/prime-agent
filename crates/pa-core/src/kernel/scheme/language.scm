;; The kernel's functions for printing, text, JSON and the clock: what a cell
;; needs that R6RS has no single call for. They are the kernel API, documented
;; in the reference's scheme topic, not the dialect's: each is written with the
;; prelude's helpers (chez/prelude/print.ss, strings.ss, json.ss, builtins.ss).
;; Loaded first, so every later source of the kernel can call them.

;; Prints the value, or each of several followed by a space, then a newline;
;; a string or character as it is, anything else as `write` writes it.
(define (displayln . values)
  (apply %displayln values))

;; Each value as `display` shows it (a string without its quotes), joined by
;; spaces; a condition as its error text.
(define (to-string . values)
  (apply %to-string values))

;; The pieces of `text` between each `separator`, empty ones kept; without a
;; separator, the runs of text between whitespace.
(define/kw (text-split text [separator #f])
  (%check-string 'text-split text)
  (cond
    [(not separator) (%split-whitespace text)]
    [else
     (%check-string 'text-split separator)
     (%string-split text separator)]))

;; The strings `parts` joined by `separator` (none by default).
(define/kw (text-join parts [separator ""])
  (%check-list 'text-join parts)
  (for-each (lambda (part) (%check-string 'text-join part)) (cons separator parts))
  (%join parts separator))

;; Whether `part` is in `text`: anywhere, or with at: "start" or "end" at its
;; start or its end.
(define/kw (text-contains? text part at: [at "anywhere"])
  (%check-string 'text-contains? text)
  (%check-string 'text-contains? part)
  (cond
    [(equal? at "anywhere") (and (%string-find text part 0) #t)]
    [(equal? at "start") (%starts-with? text part)]
    [(equal? at "end") (%ends-with? text part)]
    [else (error 'text-contains? "at: takes \"anywhere\", \"start\" or \"end\"" at)]))

;; `text` without the whitespace at its start and its end.
(define (text-trim text)
  (%check-string 'text-trim text)
  (%trim-end (%trim-start text)))

;; `text` with every `old` replaced by `new`.
(define (text-replace text old new)
  (for-each (lambda (value) (%check-string 'text-replace value)) (list text old new))
  (%join (%string-split text old) new))

;; The time in milliseconds since the Unix epoch, an exact integer.
(define (clock)
  (quotient (%now-nanoseconds) 1000000))

;; JSON text as data: an object an alist with symbol keys in the text's
;; order, an array a list, null the symbol `null`, as the API's replies read.
(define (string->jsexpr text)
  (%check-string 'string->jsexpr text)
  (%json-decode text))

;; A value as compact JSON text: an alist with symbol (or string) keys an
;; object, a list or vector an array, 'null null.
(define (value->jsexpr-string value)
  (%json-encode value))
