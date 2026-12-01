;; numbers.ss: Steel's numeric builtins (vendor/steel-core/src/primitives/numbers.rs).
;;
;; Chez's numeric tower is Steel's (fixnums and bignums, exact rationals, flonums, complex
;; numbers), so most builtins are Chez's with Steel's checks and error texts in front. Steel
;; computes the transcendental functions on floats: `(sin 0)` is `0.0`, where Chez keeps an
;; exact argument exact.

(define %chez-= =)
(define %chez-< <)
(define %chez-> >)
(define %chez-<= <=)
(define %chez->= >=)
(define %chez-+ +)
(define %chez-- -)
(define %chez-* *)
(define %chez-/ /)
(define %chez-abs abs)
(define %chez-exact exact)
(define %chez-inexact inexact)
(define %chez-expt expt)
(define %chez-log log)
(define %chez-exp exp)
(define %chez-sin sin)
(define %chez-cos cos)
(define %chez-tan tan)
(define %chez-asin asin)
(define %chez-acos acos)
(define %chez-atan atan)
(define %chez-floor floor)
(define %chez-ceiling ceiling)
(define %chez-round round)
(define %chez-truncate truncate)
(define %chez-numerator numerator)
(define %chez-denominator denominator)
(define %chez-quotient quotient)
(define %chez-remainder remainder)
(define %chez-modulo modulo)
(define %chez-even? even?)
(define %chez-odd? odd?)
(define %chez-nan? nan?)
(define %chez-finite? finite?)
(define %chez-infinite? infinite?)
(define %chez-exact-integer-sqrt exact-integer-sqrt)
(define %chez-bitwise-and bitwise-and)
(define %chez-bitwise-ior bitwise-ior)
(define %chez-bitwise-xor bitwise-xor)
(define %chez-bitwise-not bitwise-not)
(define %chez-bitwise-arithmetic-shift bitwise-arithmetic-shift)
(define %chez-make-polar make-polar)
(define %chez-make-rectangular make-rectangular)
(define %chez-angle angle)
(define %chez-magnitude magnitude)
(define %chez-real-part real-part)
(define %chez-imag-part imag-part)

;; The arithmetic operators' texts, with the value shown as Steel's `{:?}` shows it.
(%rules! '("+" "-" "*" "/") "~s is not a number"
  (lambda (who)
    (lambda (irritants)
      (%type-mismatch (string-append who " expects a number, found: " (%debug (car irritants)))))))

(define -
  (case-lambda
    [(a b) (%chez-- a b)]
    [(a) (%chez-- a)]
    [() (%raise-arity "subtract_primitive expects at least 1 arguments, found: 0")]
    [arguments (%numbers-in-order "-" arguments) (apply %chez-- arguments)]))

(define /
  (case-lambda
    [(a b) (%chez-/ a b)]
    [(a) (%chez-/ a)]
    [() (%raise-arity "divide_primitive expects at least 1 arguments, found: 0")]
    [arguments (%numbers-in-order "/" arguments) (apply %chez-/ arguments)]))

;; The first argument that is not a number fails first, as in Steel.
(define (%numbers-in-order who arguments)
  (for-each (lambda (value)
              (unless (number? value)
                (%raise-type (string-append who " expects a number, found: " (%debug value)))))
            arguments))

(define +
  (case-lambda
    [(a b) (%chez-+ a b)]
    [arguments (%numbers-in-order "+" arguments) (apply %chez-+ arguments)]))

(define *
  (case-lambda
    [(a b) (%chez-* a b)]
    [arguments (%numbers-in-order "*" arguments) (apply %chez-* arguments)]))

;; Steel's `=` takes exactly two numbers.
(define (%equal-numbers-error a b)
  (%raise-type (string-append "= expects two numbers, found: " (%debug a) " and " (%debug b))))

(define =
  (case-lambda
    [(a b) (if (and (number? a) (number? b)) (%chez-= a b) (%equal-numbers-error a b))]
    [arguments (%raise-arity (%arity-text 'got "=" 2 (length arguments)))]))

;; `<` and its kin: at least one argument, every one real.
(define (%not-real value)
  (%raise-type (string-append "expected real numbers, found: " (%written value))))

(define (%ordering label chez)
  (case-lambda
    [(a b) (if (and (real? a) (real? b)) (chez a b) (%not-real (if (real? a) b a)))]
    [() (%raise-arity (string-append label " expects at least 1 arguments, found: 0"))]
    [arguments
     (for-each (lambda (value) (unless (real? value) (%not-real value))) arguments)
     (apply chez arguments)]))

(define < (%ordering "less_than" %chez-<))
(define > (%ordering "greater_than" %chez->))
(define <= (%ordering "less_than_equal" %chez-<=))
(define >= (%ordering "greater_than_equal" %chez->=))

;; A one-argument builtin that checks its argument with `ok?`, else raises `kind` with
;; `(text value)`.
(define-syntax %numeric
  (syntax-rules ()
    [(_ name label ok? kind text (value) body ...)
     (define name
       (%builtin got label (value)
         (if (ok? value) (begin body ...) (%steel-raise 'kind (text value)))))]))

(define (%found who) (lambda (value) (string-append who " found: " (%written value))))

(%numeric abs "abs" real? TypeMismatch
  (lambda (v) (string-append "abs expects a real number, found: " (%written v)))
  (x) (%chez-abs x))

(define-syntax %float-function
  (syntax-rules ()
    [(_ name label chez)
     (%numeric name label number? TypeMismatch
       (lambda (v) (string-append label " expects a number, found: " (%written v)))
       (x) (chez (if (real? x) (%chez-inexact x) x)))]))

(%float-function sin "sin" %chez-sin)
(%float-function cos "cos" %chez-cos)
(%float-function tan "tan" %chez-tan)
(%float-function atan "atan" %chez-atan)

;; asin and acos of a real outside [-1, 1] are NaN, as Rust computes them.
(%numeric asin "asin" number? TypeMismatch
  (lambda (v) (string-append "asin expects a number, found: " (%written v)))
  (x) (if (and (real? x) (> (%chez-abs x) 1)) +nan.0 (%chez-asin (%chez-inexact x))))
(%numeric acos "acos" number? TypeMismatch
  (lambda (v) (string-append "acos expects a number, found: " (%written v)))
  (x) (if (and (real? x) (> (%chez-abs x) 1)) +nan.0 (%chez-acos (%chez-inexact x))))

(define %e 2.718281828459045)

(%numeric exp "exp" real? Generic (lambda (v) "exp expected a real number")
  (x) (cond
        [(eqv? x 0) 1]
        [(%isize? x) (%chez-expt %e x)]
        [else (%chez-expt %e (%chez-inexact x))]))

(define-syntax %complex-part
  (syntax-rules ()
    [(_ name label chez)
     (%numeric name label number? TypeMismatch
       (lambda (v) (string-append label " expects a number, found " (%written v)))
       (x) (chez x))]))

(%complex-part angle "angle" (lambda (x) (if (real? x) (if (negative? x) (%chez-atan 0.0 -1.0) 0.0)
                                            (%chez-angle x))))
(%complex-part magnitude "magnitude" %chez-magnitude)
(%complex-part real-part "real-part" %chez-real-part)
(%complex-part imag-part "imag-part" %chez-imag-part)

(define-syntax %rounding
  (syntax-rules ()
    [(_ name label kind chez)
     (%numeric name label real? kind
       (lambda (v) (string-append label " expects a real number, found: " (%written v)))
       (x) (chez x))]))

(%rounding round "round" TypeMismatch %chez-round)
(%rounding ceiling "ceiling" TypeMismatch %chez-ceiling)
(%rounding truncate "truncate" TypeMismatch %chez-truncate)
(%rounding floor "floor" Generic %chez-floor)

(define numerator
  (%builtin got "numerator" (x)
    (if (and (rational? x) (exact? x))
        (%chez-numerator x)
        (%raise-generic "numerator expects an integer or rational number"))))

(define denominator
  (%builtin got "denominator" (x)
    (cond
      [(not (real? x))
       (%raise-type (string-append "ceiling expects a real number, found: " (%written x)))]
      [(exact? x) (%chez-denominator x)]
      [else (%raise-type (string-append "denominator not supported for number " (%written x)))])))

(define (%exactness name chez)
  (%builtin got name (x)
    (if (number? x)
        (if (and (eq? chez %chez-exact) (real? x) (inexact? x) (not (%chez-finite? x)))
            (%raise-conversion (string-append "no exact representation for "
                                              (if (nan? x) "NaN" "inf")))
            (chez x))
        (%raise-type (string-append "exact->inexact expects a number type, found: "
                                    (%written x))))))

(define exact (%exactness "exact" %chez-exact))
(define inexact->exact exact)
(define inexact (%exactness "inexact" %chez-inexact))
(define exact->inexact inexact)

(define square
  (%builtin got "square" (x)
    (if (number? x)
        (%chez-* x x)
        (%raise-type (string-append "square expects a number, found: " (%debug x))))))

(define-syntax %integer-predicate
  (syntax-rules ()
    [(_ name label chez)
     (define name
       (%builtin got label (x)
         (if (integer? x)
             (chez x)
             (%raise-type (string-append label " requires an integer, found: " (%debug x))))))]))

(%integer-predicate even? "even?" %chez-even?)
(%integer-predicate odd? "odd?" %chez-odd?)

(define-syntax %sign-predicate
  (syntax-rules ()
    [(_ name label test)
     (define name
       (%builtin got label (x)
         (if (real? x) (test x) (%raise-type (string-append label " expected real number")))))]))

(%sign-predicate nan? "nan?" (lambda (x) (and (inexact? x) (%chez-nan? x))))
(%sign-predicate positive? "positive?" (lambda (x) (%chez-> x 0)))
(%sign-predicate negative? "negative?" (lambda (x) (%chez-< x 0)))

(define finite?
  (%builtin got "finite?" (x)
    (if (number? x)
        (or (exact? x) (%chez-finite? (real-part x)))
        (%raise-type (string-append "finite? expects a number, found: " (%written x))))))

(define infinite?
  (%builtin got "infinite?" (x)
    (if (real? x)
        (and (inexact? x) (%chez-infinite? x))
        (%raise-type (string-append "exact->inexact expects a real number, found: "
                                    (%written x))))))

(define int? (%builtin got "int?" (x) (integer? x)))
(define float? (%builtin got "float?" (x) (and (real? x) (inexact? x))))

(define (f+ . arguments)
  (when (null? arguments) (%raise-arity "float_add expects at least 1 arguments, found: 0"))
  (for-each (lambda (x)
              (unless (float? x)
                (%raise-type (string-append "f+ expected a float, found " (%debug x)))))
            arguments)
  (apply %chez-+ arguments))

(define exact-integer-sqrt
  (%builtin got "exact-integer-sqrt" (x)
    (if (and (integer? x) (exact? x) (>= x 0))
        (%chez-call-with-values (lambda () (%chez-exact-integer-sqrt x)) list)
        (%raise-type (string-append "exact-integer-sqrt expects a non-negative integer but found "
                                    (%written x))))))

;; numbers.rs `log`: of an exact 1, 0; of machine integers and floats, a float.
(define (log . arguments)
  (unless (<= 1 (length arguments) 2)
    (%raise-arity (string-append "log expects 1 to 2 arguments, found: "
                                 (%count (length arguments)))))
  (let* ([x (car arguments)]
         [base (if (null? (cdr arguments)) %e (cadr arguments))]
         [steel-number? (lambda (v) (or (%isize? v) (and (real? v) (inexact? v))))]
         [zero-division (lambda ()
                          (%raise-generic (string-append "log: division by zero (log "
                                                         (%written x) " " (%written base) ")")))])
    (cond
      [(eqv? x 1) 0]
      [(not (and (steel-number? x) (steel-number? base)))
       (%raise-type (string-append "log expects one or two numbers, found: " (%written x)
                                   " and " (%written base)))]
      [(and (%isize? x) (%isize? base) (or (< x 0) (< base 0)))
       (%raise-generic "log: negative values not yet supported")]
      [(eqv? x 0) (zero-division)]
      [(or (eqv? base 0) (eqv? base 1)) (zero-division)]
      [else (let ([ln (lambda (v) (if (< v 0) +nan.0 (%chez-log (%chez-inexact v))))])
              (%chez-/ (ln x) (ln base)))])))

;; The count guard of src/kernel/scheme/limits.rs `Check::Count`.
(define (%guard-growth value)
  (when (and (real? value) (not (nan? value)) (> value %count-limit))
    (%raise-generic
      (string-append "the count is over " (%count %count-limit)
                     ", the most elements the kernel builds in one call: build it in pieces, "
                     "or keep the data in a file"))))

(define expt
  (%builtin got "expt" (base power)
    (%guard-growth base)
    (%guard-growth power)
    (if (and (number? base) (number? power))
        (%chez-expt base power)
        (%raise-type (string-append "expt expected two numbers but found " (%written base)
                                    " and " (%written power))))))

(define arithmetic-shift
  (%builtin exactly "arithmetic_shift" (n shift)
    (%guard-growth n)
    (%guard-growth shift)
    (if (and (%isize? n) (%isize? shift))
        (%chez-bitwise-arithmetic-shift n shift)
        (%raise-type "arithmetic-shift expected 2 integers"))))

(define (%bitwise label name chez)
  (lambda arguments
    (when (null? arguments)
      (%raise-arity (string-append name " expects at least 1 arguments, found: 0")))
    (for-each (lambda (x)
                (unless (and (integer? x) (exact? x))
                  (%raise-type (string-append label " expects an exact integer"))))
              arguments)
    (apply chez arguments)))

(define bitwise-and (%bitwise "bitwise-and" "bitwise_and" %chez-bitwise-and))
(define bitwise-ior (%bitwise "bitwise-ior" "bitwise_ior" %chez-bitwise-ior))
(define bitwise-xor (%bitwise "bitwise-xor" "bitwise_xor" %chez-bitwise-xor))
(define bitwise-not
  (%builtin exactly "bitwise_not" (x)
    (if (and (integer? x) (exact? x))
        (%chez-bitwise-not x)
        (%raise-type "bitwise-not expects an exact integer"))))

(define (%polar label chez)
  (%builtin got label (a b)
    (for-each (lambda (x)
                (unless (real? x)
                  (%raise-type (string-append label " expects a real number, found: " (%debug x)))))
              (list a b))
    (chez a b)))

(define make-polar
  (%polar "make-polar"
          (lambda (r theta)
            (let ([z (%chez-make-polar (%chez-inexact r) (%chez-inexact theta))])
              (if (zero? (%chez-imag-part z)) (%chez-real-part z) z)))))
(define make-rectangular (%polar "make-rectangular" %chez-make-rectangular))

;; Integer division: both arguments integers (an integral float counts), a zero divisor
;; refused with the operation's name.
(define (%integer-division label name chez)
  (%builtin exactly label (a b)
    (unless (and (integer? a) (integer? b))
      (%raise-type (string-append name " only supports integers")))
    (when (zero? b) (%raise-generic (string-append name ": division by zero")))
    (chez a b)))


(define quotient (%integer-division "quotient" "truncate-quotient" %chez-quotient))
(define remainder (%integer-division "remainder" "truncate-remainder" %chez-remainder))
(define modulo (%integer-division "modulo" "floor-remainder" %chez-modulo))
(define truncate-quotient (%integer-division "truncate_quotient" "truncate-quotient" %chez-quotient))
(define truncate-remainder
  (%integer-division "truncate_remainder" "truncate-remainder" %chez-remainder))
(define truncate/ (%integer-division "truncate_slash" "truncate/"
                                     (lambda (a b) (list (%chez-quotient a b)
                                                         (%chez-remainder a b)))))
(define floor-quotient
  (%integer-division "floor_quotient" "floor-quotient"
                     (lambda (a b) (%chez-floor (%chez-/ a b)))))
(define floor-remainder (%integer-division "floor_remainder" "floor-remainder" %chez-modulo))
(define floor/ (%integer-division "floor_slash" "floor/"
                                  (lambda (a b) (list (%chez-floor (%chez-/ a b))
                                                      (%chez-modulo a b)))))
(define euclidean-quotient
  (%integer-division "euclidean_quotient" "euclidean-quotient" (lambda (a b) (div a b))))
(define euclidean-remainder
  (%integer-division "euclidean_remainder" "euclidean-remainder" (lambda (a b) (mod a b))))
(define euclidean/ (%integer-division "euclidean_slash" "euclidean/"
                                      (lambda (a b) (list (div a b) (mod a b)))))
