;; The Steel dialect's names that skills, prompts, scripts and tests still
;; call, kept for one release as deprecated aliases (deprecated/aliases.txt):
;; each tells once per kernel which call replaces it, then does what it did
;; for the data a cell has now. `hash` builds an alist, and the hash readers
;; read an alist (or a hash the kernel built). The syntax ones, `struct` and
;; `with-handler`, are the prelude's (chez/prelude/define.ss).

;; Lists.
(define (first items) (%deprecated "first") (car items))
(define (rest items) (%deprecated "rest") (cdr items))
(define (last items) (%deprecated "last") (car (last-pair items)))
(define (take items n) (%deprecated "take") (list-head items n))
(define (drop items n) (%deprecated "drop") (list-tail items n))
(define/kw (range start [end #f])
  (%deprecated "range")
  (if end
      (map (lambda (i) (+ start i)) (iota (max 0 (- end start))))
      (iota start)))
(define (foldl function init items)
  (%deprecated "foldl")
  (fold-left (lambda (acc item) (function item acc)) init items))
(define (empty? value) (%deprecated "empty?") (null? value))

;; Predicates.
(define (void? value) (%deprecated "void?") (%void? value))
(define (int? value) (%deprecated "int?") (integer? value))
(define (float? value) (%deprecated "float?") (and (real? value) (inexact? value)))
(define (bool? value) (%deprecated "bool?") (boolean? value))

;; Text.
(define/kw (string-join parts [separator ""])
  (%deprecated "string-join")
  (text-join parts separator))
(define (split-many text separator) (%deprecated "split-many") (text-split text separator))
(define (split-whitespace text) (%deprecated "split-whitespace") (text-split text))
(define (trim text) (%deprecated "trim") (text-trim text))
(define (string-contains? text part) (%deprecated "string-contains?") (text-contains? text part))
(define (starts-with? text part) (%deprecated "starts-with?") (text-contains? text part at: "start"))
(define (ends-with? text part) (%deprecated "ends-with?") (text-contains? text part at: "end"))
(define (string-replace text old new) (%deprecated "string-replace") (text-replace text old new))

;; Maps: `hash` builds an alist, a later key's value replacing an earlier one's in its place.
(define (hash . arguments)
  (%deprecated "hash")
  (let loop ([arguments arguments] [fields '()])
    (cond
      [(null? arguments) (reverse fields)]
      [(null? (cdr arguments)) (error 'hash "a key has no value after it" (car arguments))]
      [(assoc (car arguments) fields)
       => (lambda (field)
            (set-cdr! field (cadr arguments))
            (loop (cddr arguments) fields))]
      [else (loop (cddr arguments) (cons (cons (car arguments) (cadr arguments)) fields))])))
(define (hash-ref table key) (%deprecated "hash-ref") (%hash-ref table key))
(define (hash-try-get table key) (%deprecated "hash-try-get") (%hash-try-get table key))
(define (hash-contains? table key) (%deprecated "hash-contains?") (%hash-contains? table key))
(define (hash-insert table key value) (%deprecated "hash-insert") (%hash-insert table key value))
(define (hash-remove table key) (%deprecated "hash-remove") (%hash-remove table key))
(define (hash-keys->list table) (%deprecated "hash-keys->list") (%hash-keys->list table))
(define (hash-values->list table) (%deprecated "hash-values->list") (%hash-values->list table))
(define (hash->list table) (%deprecated "hash->list") (%hash->list table))
(define (hash-length table) (%deprecated "hash-length") (%hash-length table))

;; Errors and the clock.
(define (error-object? value) (%deprecated "error-object?") (condition? value))
(define (error-object-message value)
  (%deprecated "error-object-message")
  (%error-object-message value))
(define (current-milliseconds) (%deprecated "current-milliseconds") (clock))
