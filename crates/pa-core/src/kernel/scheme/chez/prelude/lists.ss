;; lists.ss: the list procedures the prelude defines: `map` in list order (a kernel rule),
;; `member`, `assoc` and `filter` with the kernel's `equal?`, `add1` and `sub1`, the `c[ad]+r`
;; compositions, and `sort` with its deprecated argument order. The rest are Chez's own, with
;; Chez's errors.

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

(define (member value lst)
  (%check-list 'member lst)
  (let loop ([lst lst])
    (cond [(null? lst) #f] [(equal? value (car lst)) lst] [else (loop (cdr lst))])))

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

(define (assoc obj lst)
  (cond [(null? lst) #f] [(equal? (car (car lst)) obj) (car lst)] [else (assoc obj (cdr lst))]))

(define (filter function lst)
  (define (filter-inner function accum lst)
    (if (null? lst)
        (%chez-reverse accum)
        (let ([next (car lst)])
          (if (function next)
              (filter-inner function (%chez-cons next accum) (cdr lst))
              (filter-inner function accum (cdr lst))))))
  (filter-inner function '() lst))

(define (add1 n)
  (if (number? n) (+ 1 n) (%raise-type 'add1 "~s is not a number" n)))

(define (sub1 n)
  (if (number? n) (- n 1) (%raise-type 'sub1 "~s is not a number" n)))

(define (zero? n) (= n 0))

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
