;; iterators.ss: Steel's transducers (vendor/steel-core/src/primitives/transducers.rs):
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
    [else (%raise-type (string-append "transduce: cannot iterate over " (%written source)))]))

(define (%check-count style label count arguments)
  (unless (= (length arguments) count)
    (%raise-arity (%arity-text style label count (length arguments)))))

;; `(%define-transducer name (param ...) check (items) body ...)`: `check` refuses a bad
;; argument before the transducer is made.
(define-syntax %define-transducer
  (syntax-rules ()
    [(_ name (param ...) check (items) body ...)
     (define (name . arguments)
       (%check-count 'got (symbol->string 'name) (length '(param ...)) arguments)
       (apply (lambda (param ...) check (%step (lambda (items) body ...))) arguments))]))

(define (%function-argument label f)
  (unless (procedure? f)
    (%raise-type (string-append label " expects a function, found: " (%debug f)))))

(define (%integer-argument label n)
  (unless (%isize? n) (%raise-type (string-append label " expects an integer"))))

(define (%iterable? v) (or (list? v) (%any-vector? v) (string? v)))

(%define-transducer mapping (f) (%function-argument "mapping" f) (items) (%chez-map f items))
(%define-transducer filtering (f)
  (unless (procedure? f) (%raise-type "filtering expects a function"))
  (items) (filter f items))
(%define-transducer flat-mapping (f) (%function-argument "flat-mapping" f) (items)
  (apply %chez-append (%chez-map (lambda (item) (%items-of (f item))) items)))
(%define-transducer taking (n) (%integer-argument "taking" n) (items) (take items n))
(%define-transducer dropping (n) (%integer-argument "dropping" n) (items) (list-drop items n))
(%define-transducer enumerating () #t (items)
  (let loop ([items items] [i 0])
    (if (null? items) '() (%chez-cons (list i (car items)) (loop (cdr items) (+ i 1))))))
(%define-transducer flattening () #t (items) (apply %chez-append (%chez-map %items-of items)))
(%define-transducer extending (more) #t (items) (%chez-append items (%items-of more)))
(%define-transducer zipping (other)
  (unless (%iterable? other)
    (%raise-type (string-append "zipping expects an iterable, found: " (%debug other))))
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
      (%raise-type "compose only accepts transducers")))

(define-syntax %define-reducer
  (syntax-rules ()
    [(_ name label (param ...) check (items) body ...)
     (define (name . arguments)
       (unless (= (length arguments) (length '(param ...)))
         (%raise-arity (label (length arguments))))
       (apply (lambda (param ...) check (%make-reducer (lambda (items) body ...))) arguments))]))

(define (%found-label name count)
  (lambda (given) (%arity-text 'found name count given)))

(define (%only-one name)
  (lambda (given) (string-append name " expected only one argument, found " (%count given))))

(%define-reducer into-list (%found-label "into_list" 0) () #t (items) items)
(%define-reducer into-vector (%found-label "into_vector" 0) () #t (items) (%mvec-from-list items))
(%define-reducer into-sum (%found-label "into_sum" 0) () #t (items) (apply + items))
(%define-reducer into-product (%found-label "into_multiply" 0) () #t (items) (apply * items))
(%define-reducer into-count (%found-label "into_count" 0) () #t (items) (length items))
(%define-reducer into-string (%found-label "into_string" 0) () #t (items)
  (apply string-append (%chez-map (lambda (x) (if (char? x) (string x) x)) items)))
;; An item of `into-hashmap`: a two-item list or immutable vector, or a pair.
(define (%hash-pair item)
  (define (two-items items shown)
    (if (= (length items) 2)
        items
        (%steel-raise 'Generic
                      (string-append "Hashmap iterator expects an iterable with two elements, "
                                     "found: " shown))))
  (define (debug-items items)
    (string-append "[" (%join (%chez-map (lambda (x) (%print x 'debug)) items) ", ") "]"))
  (cond
    [(list? item) (two-items item (debug-items item))]
    [(%chez-vector? item)
     (let ([items (%chez-vector->list item)])
       (two-items items (string-append "Gc(" (debug-items items) ")")))]
    [(pair? item) (list (car item) (cdr item))]
    [else (%raise-type (string-append "Unable to convert: " (%written item)
                                      " to pair that can be used to construct a hashmap"))]))

(%define-reducer into-hashmap (%found-label "into_hashmap" 0) () #t (items)
  (fold-left (lambda (table item)
               (let ([pair (%hash-pair item)]) (%hash-set table (car pair) (cadr pair))))
             %empty-hash items))
(%define-reducer into-hashset (%found-label "into_hashset" 0) () #t (items) (%set-of items))
(%define-reducer into-last (%found-label "into_last" 0) () #t (items)
  (if (null? items) #f (last items)))
(%define-reducer into-nth (%only-one "nth") (n)
  (unless (%usize? n)
    (%raise-type (string-append "nth expected a (postive) integer, found: " (%written n))))
  (items) (if (< n (length items)) (list-ref items n) #f))
(%define-reducer into-reducer (%found-label "reducer" 2) (f init) #t (items)
  (foldl (lambda (x acc) (f acc x)) init items))
(%define-reducer into-for-each (%only-one "for_each") (f) #t (items) (%chez-for-each f items))

(define (transduce . arguments)
  (when (< (length arguments) 2)
    (%raise-arity (string-append "transduce expects at least 2 arguments, found: "
                                 (%count (length arguments)))))
  (let* ([source (car arguments)] [rest (cdr arguments)]
         [backwards (%chez-reverse rest)] [reducer (car backwards)]
         [transducers (%chez-reverse (cdr backwards))])
    (unless (%reducer? reducer)
      (%raise-type (string-append "transduce requires that the last argument be a reducer, found: "
                                  (%written reducer))))
    ((%reducer-fold reducer)
     (fold-left (lambda (items transducer)
                  (fold-left (lambda (items step) (step items)) items (%transducer-steps transducer)))
                (%items-of source)
                transducers))))
