;; lists.ss: the list builtins Chez does not have as Steel has them (steel-core 0.8.3
;; src/primitives/lists.rs and the list functions of src/scheme/stdlib.scm).
;;
;; R6RS's and Chez's list procedures are Chez's own, with Chez's errors. A Steel-only builtin
;; checks its arguments and raises as Chez's builtins do (`Exception in first: () is not a
;; non-empty list`); one stdlib.scm defines in Scheme fails where its body does (`(car 5)`
;; inside `foldl` is car's error).

;; Chez's list procedures this file rebinds, for prelude code.
(define %chez-for-each for-each)
(define %chez-member member)
(define %chez-append append)
(define %chez-reverse reverse)
(define %chez-apply apply)
(define %chez-list-tail list-tail)
(define %chez-assoc assoc)
(define %chez-memv memv)
(define %chez-list? list?)
(define %chez-list->string list->string)
(define %chez-vector->list vector->list)

;; Lists.

(define (first lst)
  (if (pair? lst) (car lst) (%raise-type 'first "~s is not a non-empty list" lst)))

(define (rest lst)
  (if (pair? lst) (cdr lst) (%raise-type 'rest "~s is not a non-empty list" lst)))

(define (last lst)
  (%check-list 'last lst)
  (if (null? lst)
      (%raise-type 'last "~s is not a non-empty list" lst)
      (let loop ([lst lst]) (if (null? (cdr lst)) (car lst) (loop (cdr lst))))))

(define (second lst)
  (%check-list 'second lst)
  (if (and (pair? lst) (pair? (cdr lst)))
      (cadr lst)
      (%raise-type 'second "~s has no second element" lst)))

(define (third lst)
  (%check-list 'third lst)
  (if (and (pair? lst) (pair? (cdr lst)) (pair? (cddr lst)))
      (caddr lst)
      (%raise-type 'third "~s has no third element" lst)))

(define (take lst n)
  (%check-list 'take lst)
  (%check-count 'take n)
  (let loop ([lst lst] [n n])
    (if (or (zero? n) (null? lst)) '() (cons (car lst) (loop (cdr lst) (- n 1))))))

(define (list-drop lst n)
  (%check-list 'list-drop lst)
  (let loop ([lst lst] [n (%usize-wrap 'list-drop n)])
    (if (or (zero? n) (null? lst)) lst (loop (cdr lst) (- n 1)))))

(define (try-list-ref lst index)
  (%check-list 'try-list-ref lst)
  (%check-count 'try-list-ref index)
  (and (< index (length lst)) (list-ref lst index)))

(define (cdr-null? lst)
  (if (pair? lst) (null? (cdr lst)) (%raise-type 'cdr-null? "~s is not a non-empty list" lst)))

(define (empty? value) (null? value))

(define (member value lst)
  (%check-list 'member lst)
  (let loop ([lst lst])
    (cond [(null? lst) #f] [(equal? value (car lst)) lst] [else (loop (cdr lst))])))

(define (list-contains value lst)
  (%check-list 'list-contains lst)
  (and (member value lst) #t))

(define (push-back lst value)
  (%check-list 'push-back lst)
  (%chez-append lst (list value)))

(define range
  (case-lambda
    [(upper) (range 0 upper)]
    [(lower upper)
     (for-each %guard-count (list lower upper))
     (for-each (lambda (value) (%check-int 'range value)) (list lower upper))
     (let loop ([i (- upper 1)] [acc '()])
       (if (< i lower) acc (loop (- i 1) (%chez-cons i acc))))]))

;; The list functions of stdlib.scm, as Steel defines them (their errors are those of the
;; builtins they call).
(define id (lambda (obj) obj))
(define flip (lambda (func) (lambda (arg1 arg2) (func arg2 arg1))))
(define curry (lambda (func arg1) (lambda (arg) (func arg1 arg))))
(define curry2 (lambda (func arg1) (lambda (arg2 arg3) (func arg1 arg2 arg3))))

;; `map` applies `function` in list order, a kernel rule (the order R6RS leaves unspecified),
;; so the first error is the first bad item's; it checks its arguments as Chez's does: a
;; procedure, and proper lists of one length.
(define (%same-lengths who lists)
  (let ([n (length (car lists))])
    (for-each (lambda (lst)
                (unless (= (length lst) n)
                  (%raise-generic who "lists ~s and ~s differ in length" (car lists) lst)))
              (cdr lists))))

(define (map function list1 . more-lists)
  (define (some? function list)
    (and (pair? list) (or (function (car list)) (some? function (cdr list)))))
  (define (map1 func accum lst)
    (if (null? lst)
        (%chez-reverse accum)
        (let* ([value (func (car lst))] [rest (cdr lst)])
          (map1 func (%chez-cons value accum) rest))))
  (define (map-many func accum lsts)
    (if (some? null? lsts)
        (%chez-reverse accum)
        (let* ([value (%chez-apply func (map1 car '() lsts))] [rest (map1 cdr '() lsts)])
          (map-many func (%chez-cons value accum) rest))))
  (unless (procedure? function) (%raise-type 'map "~s is not a procedure" function))
  (for-each (lambda (lst) (%check-list 'map lst)) (%chez-cons list1 more-lists))
  (if (null? more-lists)
      (map1 function '() list1)
      (let ([lists (%chez-cons list1 more-lists)])
        (%same-lengths 'map lists)
        (if (some? null? lists) '() (map-many function '() lists)))))

;; Steel evaluates a call's arguments left to right; where that order shows (which error a
;; bad argument raises first), the body says so with `let*`.
(define (foldl func accum lst)
  (if (null? lst)
      accum
      (let* ([next (func (car lst) accum)] [rest (cdr lst)]) (foldl func next rest))))

(define (foldr func accum lst)
  (if (null? lst)
      accum
      (let* ([item (car lst)] [rest (foldr func accum (cdr lst))]) (func item rest))))

(define (unfold func init stop?)
  (if (stop? init)
      (%chez-cons init '())
      (%chez-cons init (unfold func (func init) stop?))))

(define (fold func accum lst) (foldl func accum lst))
(define (reduce func accum lst) (foldl func accum lst))

(define mem-helper
  (lambda (pred op) (lambda (acc next) (if (and (not acc) (pred (op next))) next acc))))

(define (memf proc lst)
  (cond [(null? lst) #f] [(proc (car lst)) lst] [else (memf proc (cdr lst))]))

(define (contains? pred? lst)
  (cond [(empty? lst) #f] [(pred? (car lst)) #t] [else (contains? pred? (cdr lst))]))

(define (assoc obj lst)
  (cond [(null? lst) #f] [(equal? (car (car lst)) obj) (car lst)] [else (assoc obj (cdr lst))]))

(define (assf proc lst)
  (cond [(null? lst) #f] [(proc (car (car lst))) (car lst)] [else (assf proc (cdr lst))]))

(define (findf proc lst)
  (cond [(null? lst) #f] [(proc (car lst)) (car lst)] [else (findf proc (cdr lst))]))

(define (filter function lst)
  (define (filter-inner function accum lst)
    (if (null? lst)
        (%chez-reverse accum)
        (let ([next (car lst)])
          (if (function next)
              (filter-inner function (%chez-cons next accum) (cdr lst))
              (filter-inner function accum (cdr lst))))))
  (filter-inner function '() lst))

(define even-rec? (lambda (x) (if (= x 0) #t (odd-rec? (- x 1)))))
(define odd-rec? (lambda (x) (if (= x 0) #f (even-rec? (- x 1)))))

(define sum (lambda (x) (reduce + 0 x)))

(define (add1 n)
  (if (number? n) (+ 1 n) (%raise-type 'add1 "~s is not a number" n)))

(define (sub1 n)
  (if (number? n) (- n 1) (%raise-type 'sub1 "~s is not a number" n)))

(define (zero? n) (= n 0))

(define (drop lst n)
  (define (loop lst n) (if (zero? n) lst (loop (cdr lst) (sub1 n))))
  (if (< n 0) (%raise-type 'drop "~s is not a nonnegative count" n) (loop lst n)))

(define (slice l offset n) (take (drop l offset) n))

(define (flatten lst)
  (cond
    [(null? lst) '()]
    [(pair? lst) (append (flatten (car lst)) (flatten (cdr lst)))]
    [else (list lst)]))


(define (vector->list v . remaining)
  (cond
    [(immutable-vector? v) (apply immutable-vector->list (%chez-cons v remaining))]
    [(mutable-vector? v) (apply mutable-vector->list (%chez-cons v remaining))]
    [else (%raise-type 'vector->list "~s is not a vector" v)]))

;; stdlib.scm's `c[ad]+r`, each a closure over car and cdr.
(define caar (lambda (pair) (car (car pair))))
(define cadr (lambda (pair) (car (cdr pair))))
(define cdar (lambda (pair) (cdr (car pair))))
(define cddr (lambda (pair) (cdr (cdr pair))))
(define caaar (lambda (pair) (car (car (car pair)))))
(define caadr (lambda (pair) (car (car (cdr pair)))))
(define cadar (lambda (pair) (car (cdr (car pair)))))
(define caddr (lambda (pair) (car (cdr (cdr pair)))))
(define cdaar (lambda (pair) (cdr (car (car pair)))))
(define cdadr (lambda (pair) (cdr (car (cdr pair)))))
(define cddar (lambda (pair) (cdr (cdr (car pair)))))
(define cdddr (lambda (pair) (cdr (cdr (cdr pair)))))
(define caaaar (lambda (pair) (car (car (car (car pair))))))
(define caaadr (lambda (pair) (car (car (car (cdr pair))))))
(define caadar (lambda (pair) (car (car (cdr (car pair))))))
(define caaddr (lambda (pair) (car (car (cdr (cdr pair))))))
(define cadaar (lambda (pair) (car (cdr (car (car pair))))))
(define cadadr (lambda (pair) (car (cdr (car (cdr pair))))))
(define caddar (lambda (pair) (car (cdr (cdr (car pair))))))
(define cadddr (lambda (pair) (car (cdr (cdr (cdr pair))))))
(define cdaaar (lambda (pair) (cdr (car (car (car pair))))))
(define cdaadr (lambda (pair) (cdr (car (car (cdr pair))))))
(define cdadar (lambda (pair) (cdr (car (cdr (car pair))))))
(define cdaddr (lambda (pair) (cdr (car (cdr (cdr pair))))))
(define cddaar (lambda (pair) (cdr (cdr (car (car pair))))))
(define cddadr (lambda (pair) (cdr (cdr (car (cdr pair))))))
(define cdddar (lambda (pair) (cdr (cdr (cdr (car pair))))))
(define cddddr (lambda (pair) (cdr (cdr (cdr (cdr pair))))))

;; `sort` is Chez's: `(sort less? list)`, a stable merge sort. For one release `(sort list
;; less?)` is taken too, with a notice: a list is never a procedure.
(define %chez-sort sort)

(define (sort a b)
  (cond
    [(and (list? a) (procedure? b))
     (#{%semantics-notice pa-kernel-%semantics-notice} 'sort #f)
     (%chez-sort b a)]
    [else (%chez-sort a b)]))
