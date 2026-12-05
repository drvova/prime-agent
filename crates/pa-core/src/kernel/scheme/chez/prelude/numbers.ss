;; numbers.ss: the numeric builtins.
;;
;; Chez's numeric tower is Steel's (fixnums and bignums, exact rationals, flonums, complex
;; numbers). The R6RS and Chez names are Chez's own procedures, with Chez's errors
;; (`Exception in +: "x" is not a number`), except `expt`, which the kernel's size guard is in
;; front of; the Steel-only names below raise their errors as Chez's builtins do.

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
(define %chez-make-polar make-polar)
(define %chez-max max)
(define %chez-min min)
(define %chez-gcd gcd)
(define %chez-lcm lcm)
(define %chez-make-rectangular make-rectangular)
(define %chez-angle angle)
(define %chez-magnitude magnitude)
(define %chez-real-part real-part)
(define %chez-imag-part imag-part)

;; `(expt base power)`: Chez's, refused past the size guard (checks.ss) before Chez builds it.
(define (expt base power)
  (when (and (number? base) (number? power)) (%guard-expt base power))
  (%chez-expt base power))

;; `finite?` and `infinite?` of any number (a complex one by its real part).
(define (finite? x)
  (if (number? x)
      (or (exact? x) (%chez-finite? (real-part x)))
      (%raise-type 'finite? "~s is not a number" x)))

(define (infinite? x)
  (if (real? x)
      (and (inexact? x) (%chez-infinite? x))
      (%raise-type 'infinite? "~s is not a real number" x)))

(define (square x)
  (if (number? x) (%chez-* x x) (%raise-type 'square "~s is not a number" x)))

(define (int? x) (integer? x))
(define (float? x) (and (real? x) (inexact? x)))

(define (f+ x . rest)
  (for-each (lambda (x) (unless (float? x) (%raise-type 'f+ "~s is not a flonum" x)))
            (cons x rest))
  (apply %chez-+ x rest))

(define (arithmetic-shift n shift)
  (for-each (lambda (x) (%check-int 'arithmetic-shift x)) (list n shift))
  (when (> shift 0) (%guard-bits (+ (bitwise-length n) shift)))
  (%chez-bitwise-arithmetic-shift n shift))

;; R7RS's integer division (Chez has R6RS's `div` and `mod`): both arguments integers (an
;; integral float counts), a zero divisor refused as Chez's `quotient` refuses it.
(define (%integer-division name chez)
  (lambda (a b)
    (for-each (lambda (x) (unless (integer? x) (%raise-type name "~s is not an integer" x)))
              (list a b))
    (when (zero? b) (%raise-type name "undefined for ~s" b))
    (chez a b)))

(define truncate-quotient (%integer-division 'truncate-quotient %chez-quotient))
(define truncate-remainder (%integer-division 'truncate-remainder %chez-remainder))
(define truncate/ (%integer-division 'truncate/
                                     (lambda (a b) (list (%chez-quotient a b)
                                                         (%chez-remainder a b)))))
(define floor-quotient
  (%integer-division 'floor-quotient (lambda (a b) (%chez-floor (%chez-/ a b)))))
(define floor-remainder (%integer-division 'floor-remainder %chez-modulo))
(define floor/ (%integer-division 'floor/
                                  (lambda (a b) (list (%chez-floor (%chez-/ a b))
                                                      (%chez-modulo a b)))))
(define euclidean-quotient (%integer-division 'euclidean-quotient (lambda (a b) (div a b))))
(define euclidean-remainder (%integer-division 'euclidean-remainder (lambda (a b) (mod a b))))
(define euclidean/ (%integer-division 'euclidean/ (lambda (a b) (list (div a b) (mod a b)))))
