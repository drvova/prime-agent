;; iterators.ss: Steel's transducers (steel-core 0.8.3 src/primitives/transducers.rs):
;; `(transduce source transducer ... reducer)` runs the source's items (a list, a vector, a
;; string's characters) through each transducer and folds what comes out with the reducer.
;;
;; A transducer is the record `%transducer` holding its steps in order; a step maps a list
;; of items to a list of items. A reducer is `%reducer`, its fold over the final items. They
;; print as `#<iterator>` and `#<reducer>`. `into-hashmap` and `into-hashset` build hash.ss's
;; hashes; `into-max` and `into-min` panic in Steel and are not provided.

(define-record-type (%transducer %make-transducer %transducer?) (fields steps))
(define-record-type (%reducer %make-reducer %reducer?) (fields fold))

(%printer-extend! %transducer? (lambda (v mode recur) "#<iterator>"))
(%printer-extend! %reducer? (lambda (v mode recur) "#<reducer>"))

(define (%step step) (%make-transducer (list step)))

(define (%items-of source)
  (cond
    [(list? source) source]
    [(%any-vector? source) (%elements source)]
    [(string? source) (%chez-string->list source)]
    [else (%raise-type 'transduce "cannot iterate over ~s" source)]))

;; `(%define-transducer name (param ...) check (items) body ...)`: `check` refuses a bad
;; argument before the transducer is made.
(define-syntax %define-transducer
  (syntax-rules ()
    [(_ name (param ...) check (items) body ...)
     (define (name param ...) check (%step (lambda (items) body ...)))]))

(define (%function-argument who f)
  (unless (procedure? f) (%not-a who f "procedure")))

(define (%integer-argument who n)
  (unless (%isize? n) (%not-an-int who n)))

(define (%iterable? v) (or (list? v) (%any-vector? v) (string? v)))

(%define-transducer mapping (f) (%function-argument 'mapping f) (items) (%chez-map f items))
(%define-transducer filtering (f) (%function-argument 'filtering f) (items) (filter f items))
(%define-transducer flat-mapping (f) (%function-argument 'flat-mapping f) (items)
  (apply %chez-append (%chez-map (lambda (item) (%items-of (f item))) items)))
(%define-transducer taking (n) (%integer-argument 'taking n) (items) (take items n))
(%define-transducer dropping (n) (%integer-argument 'dropping n) (items) (list-drop items n))
(%define-transducer enumerating () #t (items)
  (let loop ([items items] [i 0])
    (if (null? items) '() (%chez-cons (list i (car items)) (loop (cdr items) (+ i 1))))))
(%define-transducer flattening () #t (items) (apply %chez-append (%chez-map %items-of items)))
(%define-transducer extending (more) #t (items) (%chez-append items (%items-of more)))
(%define-transducer zipping (other)
  (unless (%iterable? other) (%not-a 'zipping other "list, vector or string"))
  (items)
  (let loop ([a items] [b (%items-of other)])
    (if (or (null? a) (null? b)) '() (%chez-cons (list (car a) (car b)) (loop (cdr a) (cdr b))))))
(%define-transducer interleaving (other) #t (items)
  (let loop ([a items] [b (%items-of other)])
    (if (or (null? a) (null? b)) '() (%chez-cons (car a) (%chez-cons (car b) (loop (cdr a) (cdr b)))))))

;; `compose` of transducers runs them in order.
(define (compose . parts)
  (if (for-all %transducer? parts)
      (%make-transducer (apply %chez-append (%chez-map %transducer-steps parts)))
      (%raise-type 'compose "~s are not all transducers" parts)))

(define-syntax %define-reducer
  (syntax-rules ()
    [(_ name (param ...) check (items) body ...)
     (define (name param ...) check (%make-reducer (lambda (items) body ...)))]))

(%define-reducer into-list () #t (items) items)
(%define-reducer into-vector () #t (items) (%mvec-from-list items))
(%define-reducer into-sum () #t (items) (apply + items))
(%define-reducer into-product () #t (items) (apply * items))
(%define-reducer into-count () #t (items) (length items))
(%define-reducer into-string () #t (items)
  (apply string-append (%chez-map (lambda (x) (if (char? x) (string x) x)) items)))
;; An item of `into-hashmap`: a two-item list or immutable vector, or a pair.
(define (%hash-pair item)
  (cond
    [(and (list? item) (= (length item) 2)) item]
    [(and (%chez-vector? item) (= (%chez-vector-length item) 2)) (%chez-vector->list item)]
    [(and (pair? item) (not (list? item))) (list (car item) (cdr item))]
    [else (%raise-type 'into-hashmap "~s is not a key and its value" item)]))

(%define-reducer into-hashmap () #t (items)
  (fold-left (lambda (table item)
               (let ([pair (%hash-pair item)]) (%hash-set table (car pair) (cadr pair))))
             %empty-hash items))
(%define-reducer into-hashset () #t (items) (%set-of items))
(%define-reducer into-last () #t (items)
  (if (null? items) #f (last items)))
(%define-reducer into-nth (n)
  (%check-count 'into-nth n)
  (items) (if (< n (length items)) (list-ref items n) #f))
(%define-reducer into-reducer (f init) #t (items)
  (foldl (lambda (x acc) (f acc x)) init items))
(%define-reducer into-for-each (f) #t (items) (%chez-for-each f items))

(define (transduce source . rest)
  (when (null? rest) (%raise-type 'transduce "~s has no reducer after it" source))
  (let* ([backwards (%chez-reverse rest)] [reducer (car backwards)]
         [transducers (%chez-reverse (cdr backwards))])
    (unless (%reducer? reducer) (%not-a 'transduce reducer "reducer"))
    ((%reducer-fold reducer)
     (fold-left (lambda (items transducer)
                  (fold-left (lambda (items step) (step items)) items (%transducer-steps transducer)))
                (%items-of source)
                transducers))))
