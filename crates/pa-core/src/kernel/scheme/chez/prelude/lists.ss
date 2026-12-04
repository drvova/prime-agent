;; lists.ss: Steel's list builtins (steel-core 0.8.3 src/primitives/lists.rs and the list
;; functions of steel-core 0.8.3 src/scheme/stdlib.scm).
;;
;; A builtin Steel implements in Rust checks its arguments and raises its own text; one
;; stdlib.scm defines in Scheme fails where its body does (`(car 5)` inside `foldl` is car's
;; error). Each is defined here the way Steel's is, so both kinds fail as on Steel.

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

(define first
  (%builtin got "first" (lst)
    (%check-list "first" lst)
    (if (null? lst) (%raise-generic "first resulted in an error - empty list") (car lst))))

(define rest
  (%builtin got "rest" (lst)
    (cond
      [(not (list? lst)) (%raise-type "rest expects a list")]
      [(null? lst) (%raise-generic "rest expects a non empty list")]
      [else (cdr lst)])))

(define last
  (%builtin got "last" (lst)
    (%check-list "last" lst)
    (if (null? lst)
        (%raise-generic "last resulted in an error - empty list")
        (let loop ([lst lst]) (if (null? (cdr lst)) (car lst) (loop (cdr lst)))))))

;; Rust's `{:?}` of a list, as `second` and `third` show it: `[IntV(1), StringV("a")]`.
(define (%rust-debug-list lst)
  (string-append "[" (%join (%chez-map %debug lst) ", ") "]"))

(define second
  (%builtin got "second" (lst)
    (%check-list "second" lst)
    (if (and (pair? lst) (pair? (cdr lst)))
        (cadr lst)
        (%raise-generic
          (string-append "second: index out of bounds - list did not have an element in the "
                         "second position: " (%rust-debug-list lst))))))

(define third
  (%builtin got "third" (lst)
    (%check-list "third" lst)
    (if (and (pair? lst) (pair? (cdr lst)) (pair? (cddr lst)))
        (caddr lst)
        (%raise-generic
          (string-append "third: Index out of bounds - list did not have an element in the "
                         "second position: " (%rust-debug-list lst))))))

(define take
  (%builtin got "take" (lst n)
    (%check-list "take" lst)
    (%check-int "take" n)
    (if (< n 0)
        (%raise-generic "take expects a positive integer")
        (let loop ([lst lst] [n n])
          (if (or (zero? n) (null? lst)) '() (cons (car lst) (loop (cdr lst) (- n 1))))))))

(define list-drop
  (%builtin got "list-drop" (lst n)
    (%check-list "list-drop" lst)
    (let loop ([lst lst] [n (%usize-wrap "list-drop" n)])
      (if (or (zero? n) (null? lst)) lst (loop (cdr lst) (- n 1))))))

(define try-list-ref
  (%builtin got "try-list-ref" (lst index)
    (%check-list "try-list-ref" lst)
    (%check-int "try-list-ref" index)
    (cond
      [(< index 0) (%raise-generic "list-ref expects a positive integer")]
      [(< index (length lst)) (list-ref lst index)]
      [else #f])))

(define list-tail
  (%builtin got "list-tail" (lst position)
    (define pos (%usize-wrap "list-tail" position))
    (cond
      [(list? lst)
       (if (<= pos (length lst))
           (%chez-list-tail lst pos)
           (%raise-generic
             (string-append "list-tail expects at least " (%count pos)
                            "\n                    elements in the list, found: "
                            (%count (length lst)))))]
      [(pair? lst)
       (let loop ([value (cdr lst)] [count 1])
         (cond
           [(>= count pos) value]
           [(pair? value) (loop (cdr value) (+ count 1))]
           [else (%raise-generic
                   (string-append "list-tail: index reached a\n                        non-pair: index: "
                                  (%count (+ count 1)) " in " (%written lst)))]))]
      [(zero? pos) lst]
      [else (%raise-type (string-append "list-tail expects either a list or a pair, found: "
                                        (%written lst)))])))

(define list-ref
  (%builtin got "list-ref" (lst index)
    (%check-list "list-ref" lst)
    (%check-int "list-ref" index)
    (cond
      [(< index 0)
       (%raise-generic (string-append "list-ref expects a positive integer, found: "
                                      (%count index)))]
      [(>= index (length lst))
       (%raise-generic (string-append "out of bounds index in list-ref - list length: "
                                      (%count (length lst)) ", index: " (%count index)))]
      [else (%chez-list-tail-ref lst index)])))

(define (%chez-list-tail-ref lst index) (car (%chez-list-tail lst index)))

(define cdr-null?
  (%builtin exactly "cdr_is_null" (lst)
    (cond
      [(not (list? lst))
       (%raise-type (string-append "cdr-null? expects a list, found: " (%written lst)))]
      [(null? lst) (%raise-generic "cdr-null? expects a non empty list")]
      [else (null? (cdr lst))])))

(define empty? (%builtin got "empty?" (value) (null? value)))


;; `label expects at least N arguments, found: M` (a `#[native]` with a lower bound).
(define (%at-least label expected arguments)
  (when (< (length arguments) expected)
    (%raise-arity (string-append label " expects at least " (%count expected)
                                 " arguments, found: " (%count (length arguments))))))

(define cons (%builtin got "cons" (head tail) (%chez-cons head tail)))
(define %chez-cdr cdr)
(define cdr (%builtin got "cdr" (pair) (%chez-cdr pair)))

(define reverse
  (%builtin got "reverse" (lst)
    (if (list? lst)
        (%chez-reverse lst)
        (%raise-type (string-append "reverse expects a list, found: " (%written lst))))))

;; `(append lst ... v)`: with a last argument that is not a list, the others are consed onto it.
(define (append . arguments)
  (define (expect-list value)
    (unless (list? value)
      (%raise-type (string-append "append expects a list, found: " (%written value)))))
  (cond
    [(null? arguments) '()]
    [(not (list? (%last-of arguments)))
     (let* ([backwards (%chez-reverse arguments)] [tail (car backwards)])
       (for-each expect-list (cdr backwards))
       (fold-left (lambda (acc lst) (%chez-append lst acc)) tail (cdr backwards)))]
    [else (for-each expect-list arguments) (apply %chez-append arguments)]))

(define (%last-of lst) (if (null? (cdr lst)) (car lst) (%last-of (cdr lst))))

(define (apply . arguments)
  (%at-least "apply" 2 arguments)
  (let* ([function (car arguments)]
         [backwards (%chez-reverse (cdr arguments))]
         [lst (car backwards)])
    (cond
      [(not (list? lst)) (%raise-type (string-append "apply expects a list, found: " (%written lst)))]
      [(not (procedure? function))
       (%raise-type (string-append "apply expected a function, found: " (%written function)))]
      [else (%chez-apply function (fold-left (lambda (acc x) (%chez-cons x acc)) lst
                                              (cdr backwards)))])))

(define member
  (%builtin got "member" (value lst)
    (%check-list "member" lst)
    (let loop ([lst lst])
      (cond [(null? lst) #f] [(equal? value (car lst)) lst] [else (loop (cdr lst))]))))

(define memq
  (%builtin got "memq" (value lst)
    (%check-list "memq" lst)
    (let loop ([lst lst])
      (cond [(null? lst) #f] [(%chez-eq? value (car lst)) lst] [else (loop (cdr lst))]))))

(define list-contains
  (%builtin got "list-contains" (value lst)
    (%check-list "list-contains" lst)
    (and (member value lst) #t)))

(define (push-back . arguments)
  (unless (= (length arguments) 2)
    (%raise-arity (string-append "push_back expected 2 arguments, found "
                                 (%count (length arguments)))))
  (if (list? (car arguments))
      (%chez-append (car arguments) (list (cadr arguments)))
      (%raise-type "push-back expects a list")))

(define (range . arguments)
  (unless (<= 1 (length arguments) 2)
    (%raise-arity (string-append "range expects 1 to 2 arguments, found: "
                                 (%count (length arguments)))))
  (for-each %guard-count arguments)
  (for-each (lambda (value)
              (unless (%isize? value)
                (%raise-type (string-append "range expects integer, got " (%written value)))))
            arguments)
  (let ([lower (if (null? (cdr arguments)) 0 (car arguments))]
        [upper (if (null? (cdr arguments)) (car arguments) (cadr arguments))])
    (let loop ([i (- upper 1)] [acc '()])
      (if (< i lower) acc (loop (- i 1) (%chez-cons i acc))))))

(define list->string
  (%builtin got "list->string" (lst)
    (%check-list "list->string" lst)
    (unless (for-all char? lst) (%raise-type "list->string expected a list of characters"))
    (%chez-list->string lst)))

;; The list functions of stdlib.scm, as Steel defines them (their errors are those of the
;; builtins they call).
(define id (lambda (obj) obj))
(define flip (lambda (func) (lambda (arg1 arg2) (func arg2 arg1))))
(define curry (lambda (func arg1) (lambda (arg) (func arg1 arg))))
(define curry2 (lambda (func arg1) (lambda (arg2 arg3) (func arg1 arg2 arg3))))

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
  (if (null? more-lists)
      (map1 function '() list1)
      (let ([lists (%chez-cons list1 more-lists)])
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

;; Chez's `max` and `min` (an inexact argument makes the result inexact), each argument real.
(define (max x . rest)
  (for-each (lambda (value) (unless (real? value) (%not-real value))) (%chez-cons x rest))
  (apply %chez-max x rest))
(define (min x . rest)
  (for-each (lambda (value) (unless (real? value) (%not-real value))) (%chez-cons x rest))
  (apply %chez-min x rest))

(define mem-helper
  (lambda (pred op) (lambda (acc next) (if (and (not acc) (pred (op next))) next acc))))

(define (memv obj lst)
  (cond [(null? lst) #f] [(eqv? obj (car lst)) lst] [else (memv obj (cdr lst))]))

(define (memf proc lst)
  (cond [(null? lst) #f] [(proc (car lst)) lst] [else (memf proc (cdr lst))]))

(define (contains? pred? lst)
  (cond [(empty? lst) #f] [(pred? (car lst)) #t] [else (contains? pred? (cdr lst))]))

(define (assoc obj lst)
  (cond [(null? lst) #f] [(equal? (car (car lst)) obj) (car lst)] [else (assoc obj (cdr lst))]))

(define (assq obj lst)
  (cond [(null? lst) #f] [(%chez-eq? (car (car lst)) obj) (car lst)] [else (assq obj (cdr lst))]))

(define (assv obj lst)
  (cond [(null? lst) #f] [(eqv? (car (car lst)) obj) (car lst)] [else (assv obj (cdr lst))]))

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
  (if (number? n)
      (+ 1 n)
      (%raise-type (string-append "+ expects numbers, found: 1 and " (%debug n)))))

(define (sub1 n)
  (if (number? n)
      (- n 1)
      (%raise-type (string-append "sub expected a number, found: " (%written n)))))

(define (zero? n) (= n 0))

(define (drop lst n)
  (define (loop lst n) (if (zero? n) lst (loop (cdr lst) (sub1 n))))
  (if (< n 0) (error 'drop "expects a positive number") (loop lst n)))

(define (slice l offset n) (take (drop l offset) n))

(define (flatten lst)
  (cond
    [(null? lst) '()]
    [(pair? lst) (append (flatten (car lst)) (flatten (cdr lst)))]
    [else (list lst)]))

;; Chez's `gcd` and `lcm`, of any number of integers.
(define gcd %chez-gcd)
(define lcm %chez-lcm)

(define (for-each func lst)
  (cond
    [(not (procedure? func))
     (%raise-generic (string-append " for-each expected a function, found:  "
                                    (%trim-quotes (%written func))))]
    [(not (list? lst))
     (%raise-generic (string-append " for-each expected a list, found:  "
                                    (%trim-quotes (%written lst))))]
    [else (%chez-for-each func lst)]))

(define (vector->list v . remaining)
  (cond
    [(immutable-vector? v) (apply immutable-vector->list (%chez-cons v remaining))]
    [(mutable-vector? v) (apply mutable-vector->list (%chez-cons v remaining))]
    [else (error "vector->list expects a vector, found: " v)]))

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

;; `sort` (steel-core 0.8.3 src/scheme/modules/sort.scm): by a builtin comparator, Rust's
;; stable sort of the list (`#%list-sort`); by any other procedure, the module's in-place
;; quicksort, whose order for elements neither precedes is its own.
(define (%builtin-procedure? value)
  (and (procedure? value)
       (let ([name (hashtable-ref %procedure-names value #f)])
         (and name (>= (string-length name) 10) (string=? (substring name 0 10) "#<function")))))

(define (sort l less?)
  (if (%builtin-procedure? less?)
      (begin
        (%check-list "#%list-sort" l)
        (list-sort (lambda (x y)
                     (let ([result (less? x y)])
                       (if (boolean? result)
                           result
                           (%raise-type
                             (string-append "sort expects a function that returns a boolean, found: "
                                            (%written result))))))
                   l))
      (let ([v (%chez-list->vector (let loop ([l l] [acc '()])
                               (if (null? l)
                                   (%chez-reverse acc)
                                   (loop (cdr l) (%chez-cons (car l) acc)))))])
        (%quick-1 v less?)
        (%chez-vector->list v))))

(define (%quick-1 v less?)
  (define (helper left right)
    (when (< left right)
      (let ([median (%partition v left right less?)])
        (if (< (- median left) (- right median))
            (begin (helper left (- median 1)) (helper (+ median 1) right))
            (begin (helper (+ median 1) right) (helper left (- median 1)))))))
  (helper 0 (- (%chez-vector-length v) 1)))

(define (%vector-swap! v i j)
  (let ([tmp (%chez-vector-ref v i)]) (%chez-vector-set! v i (%chez-vector-ref v j)) (%chez-vector-set! v j tmp)))

(define (%partition v left right less?)
  (define (uploop mid i)
    (let ([i (+ i 1)]) (if (and (< i right) (less? (%chez-vector-ref v i) mid)) (uploop mid i) i)))
  (define (downloop mid j)
    (let ([j (- j 1)]) (if (and (> j left) (less? mid (%chez-vector-ref v j))) (downloop mid j) j)))
  (define (ploop mid i j)
    (let* ([i (uploop mid i)] [j (downloop mid j)])
      (let ([tmp (%chez-vector-ref v i)])
        (%vector-swap! v i j)
        (%chez-vector-set! v j tmp)
        (if (< i j)
            (ploop mid i j)
            (begin (%vector-swap! v j i) (%vector-swap! v i right) (%chez-vector-set! v right tmp) i)))))
  (ploop (%chez-vector-ref v right) (- left 1) right))
