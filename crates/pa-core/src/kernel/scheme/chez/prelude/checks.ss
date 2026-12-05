;; checks.ss: how Steel's builtins check their arguments and fail, for the builtin files after
;; it (numbers.ss to builtins.ss): the errors they raise, the arity texts of each way a Rust
;; builtin is declared (`%builtin`), how an argument read as an integer, a list or a count is
;; checked, and the kernel's count, size and depth guards.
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

;; The kernel's size guard for one exact number: a builtin that can build an exact number far
;; larger than its arguments (`expt`, `arithmetic-shift`, and `string->number` and `read` on an
;; exact exponent) refuses one over 2^24 bits (2 MiB) before Chez builds it. Chez cannot refuse
;; an allocation: running out of memory ends the process and every session in it. The bound is
;; also one of time: Chez builds such a number in steps a cell cannot be stopped in, about
;; three seconds' worth at this size and minutes' at 2^27 bits.
(define %bits-limit (expt 2 24))

(define (%guard-bits bits)
  (when (> bits %bits-limit)
    (%raise-generic
      (string-append "the number is over " (%count %bits-limit)
                     " bits, the most the kernel builds in one call: use an inexact number "
                     "or a smaller exponent"))))

;; `(expt base power)` with an exact base other than 0, 1 and -1 and an exact power: each unit of
;; the power adds the base's bits (a complex base's parts together, and one more). An inexact
;; base or power gives a float, which needs no guard.
(define (%guard-expt base power)
  (when (and (exact? base) (exact? power) (real? power) (not (memv base '(0 1 -1))))
    (let* ([log2 (lambda (n) (if (= n 0) 0 (/ (%chez-log (%chez-abs n)) (%chez-log 2))))]
           [width (lambda (x) (max (log2 (numerator x)) (log2 (denominator x))))])
      (%guard-bits (* (abs power)
                      (if (real? base)
                          (width base)
                          (+ 1 (width (real-part base)) (width (imag-part base)))))))))

;; The value of a digit in radixes up to 36, or #f.
(define (%digit-value c)
  (let ([n (char->integer c)])
    (cond
      [(fx<= 48 n 57) (fx- n 48)]
      [(fx<= 97 n 122) (fx- n 87)]
      [(fx<= 65 n 90) (fx- n 55)]
      [else #f])))

;; Where number text that goes on from `start` ends: at the first delimiter Chez's reader stops
;; a number at, or `end`.
(define (%number-end text start end)
  (let loop ([i start])
    (if (and (fx< i end)
             (let ([c (string-ref text i)])
               (not (or (char-whitespace? c)
                        (memv c '(#\( #\) #\[ #\] #\{ #\} #\" #\; #\' #\` #\,))))))
        (loop (fx+ i 1))
        i)))

;; The prefixes of number text at `start` (`#e`, `#i`, `#x`, `#o`, `#b`, `#d`, `#<n>r`; a
;; number has two at most): where they end, the radix they give (`radix` when none does), and
;; whether they make the number exact.
(define (%number-prefix text start end radix)
  (let prefix ([i start] [radix radix] [exact #f] [items 0])
    (let ([c (and (fx< items 2)
                  (fx< (fx+ i 1) end)
                  (char=? (string-ref text i) #\#)
                  (string-ref text (fx+ i 1)))])
      (case c
        [(#\e #\E) (prefix (fx+ i 2) radix #t (fx+ items 1))]
        [(#\i #\I) (prefix (fx+ i 2) radix exact (fx+ items 1))]
        [(#\x #\X) (prefix (fx+ i 2) 16 exact (fx+ items 1))]
        [(#\o #\O) (prefix (fx+ i 2) 8 exact (fx+ items 1))]
        [(#\b #\B) (prefix (fx+ i 2) 2 exact (fx+ items 1))]
        [(#\d #\D) (prefix (fx+ i 2) 10 exact (fx+ items 1))]
        [(#\0 #\1 #\2 #\3 #\4 #\5 #\6 #\7 #\8 #\9)
         ;; `#<n>r`: radix n, which Chez takes from 2 to 36.
         (let digits ([j (fx+ i 1)] [n 0])
           (let ([d (and (fx< j end) (string-ref text j))])
             (cond
               [(and d (char<=? #\0 d #\9)) (digits (fx+ j 1) (min 37 (+ (* n 10) (%digit-value d))))]
               [(and d (memv d '(#\r #\R))) (prefix (fx+ j 1) (max 2 (min n 36)) exact (fx+ items 1))]
               [else (%chez-values i radix exact)])))]
        [else (%chez-values i radix exact)]))))

;; Exact number text from `start` (past its prefixes) to `end`, read in `radix`: Chez builds an
;; exact number of its exponent (`#e1e100`) or its mantissa width (`#e1.1|53`), so one that
;; would take it over the bit limit is refused. An exponent's digits are in the radix, where
;; `e`, `s`, `f`, `d` and `l` mark an exponent unless they are digits; a width's in decimal.
(define (%guard-exponents text start end radix)
  (let ([radix-bits (/ (%chez-log radix) (%chez-log 2))])
    ;; The digits of `radix` from `j`, after an optional sign, guarded as `unit-bits` each unit
    ;; of their value; then where they end.
    (define (exponent j radix unit-bits)
      (let ([j (if (and (fx< j end) (memv (string-ref text j) '(#\+ #\-))) (fx+ j 1) j)])
        (let digits ([j j] [n 0])
          (let ([d (and (fx< j end) (%digit-value (string-ref text j)))])
            (if (and d (fx< d radix))
                (digits (fx+ j 1) (min (+ %bits-limit 1) (+ (* n radix) d)))
                (begin (%guard-bits (* n unit-bits)) j))))))
    (let markers ([k start])
      (when (fx< k end)
        (let ([c (string-ref text k)])
          (cond
            [(char=? c #\|) (markers (exponent (fx+ k 1) 10 1))]
            [(and (memv c '(#\e #\E #\s #\S #\f #\F #\d #\D #\l #\L))
                  (fx>= (%digit-value c) radix))
             (markers (exponent (fx+ k 1) radix radix-bits))]
            [else (markers (fx+ k 1))]))))))

;; `string->number`'s text, read in `radix` unless it says another.
(define (%guard-number-text text radix)
  (let ([end (string-length text)])
    (let-values ([(start radix exact) (%number-prefix text 0 end radix)])
      (when exact (%guard-exponents text start (%number-end text start end) radix)))))

;; Datum text `read` takes, from `start`. Chez's reader builds a vector of the length written
;; before it (`#1000000000(0)`, `#100vu8(0)`, `#100vfx(0)`) and an exact number of its exponent
;; before anything could refuse it, so the text is refused first when it holds either over its
;; limit. Every `#` is looked at as where a read could start, inside strings, comments and
;; symbols too, which can only refuse more. The numbers in one run of text (between
;; delimiters) are scanned once for each radix they are read in.
(define (%guard-datum-text text start)
  (let ([end (string-length text)])
    (let scan ([i start] [run-end start] [radixes '()])
      (when (fx< i end)
        (if (char=? (string-ref text i) #\#)
            (let digits ([j (fx+ i 1)] [n 0])
              (let ([d (and (fx< j end) (string-ref text j))])
                (if (and d (char<=? #\0 d #\9))
                    (digits (fx+ j 1) (min (+ %count-limit 1) (+ (* n 10) (%digit-value d))))
                    (begin
                      (when (and d (fx> j (fx+ i 1)) (memv d '(#\( #\v)))
                        (%guard-count n))
                      (let-values ([(after radix exact) (%number-prefix text i end 10)])
                        (let* ([same-run (fx< i run-end)]
                               [run-end (if same-run run-end (%number-end text i end))]
                               [radixes (if same-run radixes '())])
                          (if (and exact (not (memv radix radixes)))
                              (begin
                                (%guard-exponents text after run-end radix)
                                (scan (fx+ i 1) run-end (cons radix radixes)))
                              (scan (fx+ i 1) run-end radixes))))))))
            (scan (fx+ i 1) run-end radixes))))))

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

;; ---------------------------------------------------------------------------------------------
;; Every whitelisted procedure that allocates by a count, a size hint, an exponent, a shift, or
;; a length or exponent in text it reads is guarded, in the kernel's environment, which the
;; cells' environment is copied from: one a cell reaches today is guarded where the prelude
;; defines it (`make-vector`, `make-string`, `make-bytes`, `expt`, `arithmetic-shift`,
;; `string->number`, `read`), and the rest are bound here under their own names to their
;; guarded versions, so opening one to cells needs no new guard:
;;
;;   make-list, iota                               the count (`%guard-count`)
;;   make-eq-hashtable, make-eqv-hashtable,        the size hint (`%guard-count`)
;;   make-hashtable
;;   bitwise-arithmetic-shift,                     the result's bits (`%guard-bits`)
;;   bitwise-arithmetic-shift-left,
;;   bitwise-arithmetic-shift-right (a negative shift)
;;
;; `format`, `printf` and `fprintf` take a field width from their directives (`~Na`), which no
;; guard here bounds: they stay closed to cells until one does.
(define %chez-make-list make-list)
(define %chez-iota iota)
(define %chez-make-eq-hashtable make-eq-hashtable)
(define %chez-make-eqv-hashtable make-eqv-hashtable)
(define %chez-make-hashtable make-hashtable)
(define %chez-bitwise-arithmetic-shift-left bitwise-arithmetic-shift-left)
(define %chez-bitwise-arithmetic-shift-right bitwise-arithmetic-shift-right)
(define %chez-bitwise-arithmetic-shift bitwise-arithmetic-shift)

(define (make-list n . fill) (%guard-count n) (apply %chez-make-list n fill))
(define (iota n . more) (%guard-count n) (apply %chez-iota n more))

;; The size hint, an optional last argument after `before` others.
(define (%size-hinted chez before)
  (lambda arguments
    (when (> (length arguments) before) (%guard-count (list-ref arguments before)))
    (apply chez arguments)))

(define make-eq-hashtable (%size-hinted %chez-make-eq-hashtable 0))
(define make-eqv-hashtable (%size-hinted %chez-make-eqv-hashtable 0))
(define make-hashtable (%size-hinted %chez-make-hashtable 2))

;; `n` shifted left by `shift` bits: refused past the bit bound before Chez builds it.
(define (%guard-shift n shift)
  (when (and (integer? n) (exact? n) (integer? shift) (exact? shift) (> shift 0))
    (%guard-bits (+ (bitwise-length n) shift))))

(define (bitwise-arithmetic-shift n shift)
  (%guard-shift n shift)
  (%chez-bitwise-arithmetic-shift n shift))
(define (bitwise-arithmetic-shift-left n shift)
  (%guard-shift n shift)
  (%chez-bitwise-arithmetic-shift-left n shift))
(define (bitwise-arithmetic-shift-right n shift)
  (when (and (integer? shift) (exact? shift)) (%guard-shift n (- shift)))
  (%chez-bitwise-arithmetic-shift-right n shift))
