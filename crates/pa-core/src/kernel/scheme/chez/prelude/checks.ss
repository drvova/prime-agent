;; checks.ss: how Steel's builtins check their arguments and fail, for the builtin files after
;; it (numbers.ss to builtins.ss): the errors they raise, the arity texts of each way a Rust
;; builtin is declared (`%builtin`), how an argument read as an integer, a list or a count is
;; checked, and the kernel's count guard.
;;
;; Load order matters for the builtins Chez also has: code compiled while a name is still
;; Chez's primitive keeps calling the primitive after a later file rebinds the name. So
;; numbers.ss, which rebinds `=`, `<` and the arithmetic every later file uses, comes right
;; after this file, and prelude code that must reach Chez's own version names it `%chez-...`.

(define %chez-cons cons)
(define %chez-map map)

;; Raising Steel's errors.
(define (%raise-type text) (%steel-raise 'TypeMismatch text))
(define (%raise-generic text) (%steel-raise 'Generic text))
(define (%raise-arity text) (%steel-raise 'ArityMismatch text))
(define (%raise-contract text) (%steel-raise 'ContractViolation text))
(define (%raise-conversion text) (%steel-raise 'ConversionError text))

(define (%debug value) (%print value 'debug))
(define (%count n) (number->string n))

;; The conversion error of a Rust builtin's argument: `who: Cannot convert steel value: v to
;; steel <target>`, a TypeMismatch.
(define (%not-a who value target)
  (%raise-type (string-append who ": Cannot convert steel value: " (%written value)
                              " to steel " target)))

;; `(%builtin style "label" (param ...) body ...)`: a procedure of exactly those parameters
;; whose wrong argument count fails with Steel's text for the way the builtin is declared:
;;
;; - got:     `label expected N arguments, got M` (a `#[function]`);
;; - exactly: `label expects exactly N arguments, found: M` (a `#[native]` with an arity);
;; - found:   `label expected N arguments, found M` (a closure, a struct's constructor);
;; - one:     `label expected one argument, found M` (a struct's predicate);
;; - got1:    `label expected N argument, got M` (a few meta builtins).
(define (%arity-text style label expected given)
  (let ([n (%count expected)] [m (%count given)])
    (case style
      [(got) (string-append label " expected " n " arguments, got " m)]
      [(exactly) (string-append label " expects exactly " n " arguments, found: " m)]
      [(found) (string-append label " expected " n " arguments, found " m)]
      [(one) (string-append label " expected one argument, found " m)]
      [(got1) (string-append label " expected " n " argument, got " m)]
      [else (string-append label " expected " n " arguments, got " m)])))

(define-syntax %builtin
  (syntax-rules ()
    [(_ style label (param ...) body ...)
     (case-lambda
       [(param ...) body ...]
       [arguments
        (%raise-arity (%arity-text 'style label (length '(param ...)) (length arguments)))])]))

;; An argument a builtin reads as a machine integer (`isize`): an exact integer that fits.
(define (%isize? value)
  (and (integer? value) (exact? value) (<= (- (expt 2 63)) value (- (expt 2 63) 1))))

(define (%usize? value)
  (and (integer? value) (exact? value) (<= 0 value (- (expt 2 64) 1))))

;; The conversion error Steel gives for an argument it reads as an `isize` or `usize`.
(define (%not-an-int who value)
  (%raise-type (string-append who ": Expected number, found: " (%written value))))

;; An argument Steel reads as a `usize`: an integer, a negative one wrapping around 2^64 as
;; Rust's cast does.
(define (%usize-wrap who value)
  (if (%isize? value) (modulo value (expt 2 64)) (%not-an-int who value)))

(define (%check-list who value)
  (unless (list? value) (%not-a who value "list")))

(define (%check-int who value)
  (unless (%isize? value) (%not-an-int who value)))

;; The kernel's count guard (src/kernel/scheme/limits.rs `Check::Size`): a count a builtin
;; allocates by is from zero to 2^24.
(define %count-limit (expt 2 24))

(define (%guard-count value)
  (when (and (real? value) (not (nan? value)))
    (cond
      [(< value 0)
       (%raise-generic "the count is negative: a builtin that builds by a count takes zero or more")]
      [(> value %count-limit)
       (%raise-generic
         (string-append "the count is over " (%count %count-limit)
                        ", the most elements the kernel builds in one call: build it in pieces, "
                        "or keep the data in a file"))])))

;; The kernel's depth guard for code (limits.rs `SOURCE_DEPTH`, `Check::Code`): code a cell
;; reads or evaluates nests at most this deep. A shared or cyclic part is walked once.
(define %source-depth 1000)

(define (%nests-deeper-than? value levels)
  (let ([seen (make-eq-hashtable)])
    (let walk ([value value] [levels levels])
      (cond
        [(pair? value)
         (or (= levels 0)
             (let loop ([items value])
               (and (pair? items)
                    (not (hashtable-contains? seen items))
                    (begin
                      (hashtable-set! seen items #t)
                      (or (walk (car items) (- levels 1)) (loop (cdr items)))))))]
        [(vector? value)
         (or (= levels 0)
             (exists (lambda (item) (walk item (- levels 1))) (vector->list value)))]
        [else #f]))))

(define (%code-too-deep suffix)
  (%raise-generic (string-append "the code is nested deeper than " (%count %source-depth)
                                 " levels, which the kernel does not compile" suffix)))

;; Steel's `eval`, behind the guard as `limits.rs` puts it.
(define (eval expression)
  (when (%nests-deeper-than? expression %source-depth) (%code-too-deep ""))
  (%ordered-eval expression))

;; The texts joined by `separator`.
(define (%join texts separator)
  (if (null? texts)
      ""
      (apply string-append
             (car texts)
             (let loop ([texts (cdr texts)])
               (if (null? texts) '() (cons separator (cons (car texts) (loop (cdr texts)))))))))
;; `f` of each item, in order (Chez's `map` calls `f` in no set order, and the first error
;; must be the first bad item's, as in Steel).
(define (%map-in-order f items)
  (let loop ([items items] [acc '()])
    (if (null? items)
        (reverse acc)
        (let ([value (f (car items))]) (loop (cdr items) (%chez-cons value acc))))))
