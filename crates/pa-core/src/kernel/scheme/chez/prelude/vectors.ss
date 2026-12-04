;; vectors.ss: Steel's vectors and bytevectors (steel-core 0.8.3 src/primitives/vectors.rs,
;; bytevectors.rs).
;;
;; A vector is Chez's: a literal `#(1 2)`, `vector`, `make-vector`, `list->vector`, and
;; every R6RS vector procedure takes one. Steel's growable vector (`mutable-vector`), which
;; grows and shrinks in place (`vector-push!`, `mutable-vector-pop!`), is the record `%mvec`:
;; a Chez vector as its buffer and the count of elements in use. Only Steel's own names make
;; or grow one; the vector procedures read and write it too. Both print as `#(...)`, and both
;; are `vector?`.
;;
;; Steel's bytevectors are Chez's bytevectors; `bytes-push!` and `bytes-clear!` change a
;; bytevector's length in place, which a Chez bytevector cannot, so they are not provided.

(define %chez-vector vector)
(define %chez-vector? vector?)
(define %chez-vector-ref vector-ref)
(define %chez-vector-set! vector-set!)
(define %chez-vector-length vector-length)

(define %chez-list->vector list->vector)
(define %chez-make-vector make-vector)
(define %chez-vector-fill! vector-fill!)
(define %chez-bytevector? bytevector?)
(define %chez-bytevector-copy bytevector-copy)
(define %chez-make-bytevector make-bytevector)
(define %chez-utf8->string utf8->string)

(define-record-type (%mvec %make-mvec %mvec?)
  (fields (mutable buffer) (mutable count)))

(define (%mvec-from-list lst)
  (let ([v (%chez-list->vector lst)]) (%make-mvec v (%chez-vector-length v))))

(define (%mvec->list v)
  (let ([buffer (%mvec-buffer v)])
    (let loop ([i (- (%mvec-count v) 1)] [acc '()])
      (if (< i 0) acc (loop (- i 1) (%chez-cons (%chez-vector-ref buffer i) acc))))))

;; The elements of either vector, as a list.
(define (%elements v) (if (%mvec? v) (%mvec->list v) (%chez-vector->list v)))

(define (%any-vector? v) (or (%mvec? v) (%chez-vector? v)))

(define (%vector-count v) (if (%mvec? v) (%mvec-count v) (%chez-vector-length v)))

(define (%vector-at v i) (if (%mvec? v) (%chez-vector-ref (%mvec-buffer v) i) (%chez-vector-ref v i)))

(define (%mvec-push! v value)
  (let ([buffer (%mvec-buffer v)] [count (%mvec-count v)])
    (when (= count (%chez-vector-length buffer))
      (let ([grown (%chez-make-vector (max 4 (* 2 count)) 0)])
        (let loop ([i 0])
          (when (< i count) (%chez-vector-set! grown i (%chez-vector-ref buffer i)) (loop (+ i 1))))
        (%mvec-buffer-set! v grown)))
    (%chez-vector-set! (%mvec-buffer v) count value)
    (%mvec-count-set! v (+ count 1))))

;; Steel's `Debug` quotes only the immutable vector, so a mutable one shows as written there.
(%printer-extend! %mvec?
  (lambda (v mode recur)
    (recur (%chez-list->vector (%mvec->list v)) (if (eq? mode 'debug) 'write mode))))

;; Steel's `equal?` compares a mutable vector by its elements, with either vector; as a hash
;; key it hashes apart from an immutable one (hash.ss).
(%equal-extend! %mvec? (lambda (v) (%chez-list->vector (%mvec->list v))) 37)

(define (vector . items) (%chez-list->vector items))
(define (mutable-vector . items) (%mvec-from-list items))
(define (immutable-vector . items) (%chez-list->vector items))
(define vector-immutable immutable-vector)

(define vector? (%builtin got "vector?" (v) (%any-vector? v)))
(define (mutable-vector? . arguments) (and (pair? arguments) (%mvec? (car arguments))))
(define (immutable-vector? . arguments) (and (pair? arguments) (%chez-vector? (car arguments))))

(define (%mutable-only who v)
  (unless (%mvec? v) (%not-a who v "mutable vector")))

(define (%vector-type-text who)
  (string-append who ": Cannot convert steel value to the specified type: "
                 "&steel::rvals::SteelVector or "
                 "&steel::values::closed::HeapRef<alloc::vec::Vec<steel::rvals::SteelVal>>"))

(define vector-length
  (%builtin got "vector-length" (v)
    (if (%any-vector? v) (%vector-count v) (%raise-type (%vector-type-text "vector-length")))))

(define vector-ref
  (%builtin got "vector-ref" (v i)
    (cond
      [(not (%any-vector? v))
       (%raise-type (string-append "vector-ref expected a vector and a number, found: "
                                   (%debug v) " and " (%debug i)))]
      [(not (and (integer? i) (exact? i)))
       (%raise-type (string-append "vector-ref expects an integer index, found: " (%debug i)))]
      [(< i 0) (%raise-generic (string-append "vector-ref expects a positive integer, found: "
                                              (%count i)))]
      [(>= i (%vector-count v))
       (%raise-generic
         (if (%mvec? v)
             (string-append "index out of bounds, index given: " (%count i)
                            ", length of vector: " (%count (%vector-count v)))
             (string-append "Index out of bounds - attempted to access index: " (%count i)
                            " with length: " (%count (%vector-count v)))))]
      [else (%vector-at v i)])))

(define (%mvec-index who v i)
  (%mutable-only who v)
  (%vector-index who v i))

;; An index into either vector, for a procedure that writes it.
(define (%vector-index who v i)
  (unless (%any-vector? v) (%not-a who v "mutable vector"))
  (unless (%usize? i) (%expected-number who i))
  (when (>= i (%vector-count v))
    (%raise-generic (string-append "index out of bounds, index given: " (%count i)
                                   ", length of vector: " (%count (%vector-count v))))))

;; The Chez vector that holds either vector's elements from index 0.
(define (%vector-buffer v) (if (%mvec? v) (%mvec-buffer v) v))

(define vector-set!
  (%builtin got "vector-set!" (v i value)
    (%vector-index "vector-set!" v i)
    (%chez-vector-set! (%vector-buffer v) i value)))

(define mut-vector-ref
  (%builtin exactly "mut_vec_get" (v i)
    (unless (%mvec? v)
      (%raise-type (string-append "mut-vector-ref expects a vector, found: " (%debug v))))
    (%mvec-index "mut-vector-ref" v i)
    (%chez-vector-ref (%mvec-buffer v) i)))

(define mut-vec-len
  (%builtin got "mut-vec-len" (v) (%mutable-only "mut-vec-len" v) (%mvec-count v)))

(define vector-push!
  (%builtin exactly "mut_vec_push" (v value)
    (unless (%mvec? v)
      (%raise-type (string-append "vector-push! expects a vector, found: " (%debug v))))
    (%mvec-push! v value)))

(define vector-append!
  (%builtin exactly "mut_vec_append" (v other)
    (unless (%mvec? v)
      (%raise-type (string-append "vector-append! expects a vector in the first position, found: "
                                  (%debug v))))
    (for-each (lambda (x) (%mvec-push! v x)) (%elements other))))

(define mutable-vector-pop!
  (%builtin got "mutable-vector-pop!" (v)
    (%mutable-only "mutable-vector-pop!" v)
    (if (zero? (%mvec-count v))
        #f
        (let ([count (- (%mvec-count v) 1)])
          (%mvec-count-set! v count)
          (%chez-vector-ref (%mvec-buffer v) count)))))

(define mutable-vector->clear
  (%builtin got "mutable-vector->clear" (v)
    (%mutable-only "mutable-vector->clear" v)
    (%mvec-count-set! v 0)
    (%mvec-buffer-set! v (%chez-make-vector 0))))

(define mutable-vector->list
  (lambda arguments
    (%required "mutable-vector->list" 1 arguments)
    (%mutable-only "mutable-vector->list" (car arguments))
    (%slice-list (%mvec->list (car arguments)) (cdr arguments))))

(define immutable-vector->list
  (lambda arguments
    (%required "immutable-vector->list" 1 arguments)
    (unless (%chez-vector? (car arguments))
      (%not-a "immutable-vector->list" (car arguments) "vector"))
    (%slice-list (%chez-vector->list (car arguments)) (cdr arguments))))

;; The items from `start` to `end` of the optional range arguments.
(define (%slice-list items range)
  (let* ([start (if (pair? range) (car range) 0)]
         [end (if (and (pair? range) (pair? (cdr range))) (cadr range) (length items))])
    (let loop ([items (list-tail items start)] [n (- end start)])
      (if (or (<= n 0) (null? items)) '() (%chez-cons (car items) (loop (cdr items) (- n 1)))))))

(define (%chars->string who items)
  (unless (for-all char? items) (%raise-type (string-append who " expected a vector of characters")))
  (list->string items))

(define mutable-vector->string
  (%builtin got "mutable-vector->string" (v)
    (%mutable-only "mutable-vector->string" v)
    (%chars->string "mutable-vector->string" (%mvec->list v))))

(define immutable-vector->string
  (%builtin got "immutable-vector->string" (v)
    (unless (%chez-vector? v) (%not-a "immutable-vector->string" v "vector"))
    (%chars->string "immutable-vector->string" (%chez-vector->list v))))

(define vector->string
  (%builtin got "vector->string" (v)
    (if (%any-vector? v)
        (%chars->string "vector->string" (%elements v))
        (%raise-type (%vector-type-text "vector->string")))))

(define list->vector
  (%builtin got "list->vector" (lst) (%check-list "list->vector" lst) (%chez-list->vector lst)))

(define (make-vector . arguments)
  (when (null? arguments)
    (%raise-arity "make_vector expects at least 1 arguments, found: 0"))
  (%guard-count (car arguments))
  (if (and (<= (length arguments) 2) (%usize? (car arguments)))
      (%chez-make-vector (car arguments) (if (pair? (cdr arguments)) (cadr arguments) 0))
      (%raise-type (string-append "make-vector expects a positive integer, and optionally a value "
                                  "to initialize the vector with, found: ["
                                  (%join (%chez-map %debug arguments) ", ") "]"))))

(define (make-immutable-vector . arguments)
  (when (> (length arguments) 2)
    (%raise-arity "make-immutable-vector expects at most 2 arguments"))
  (if (null? arguments)
      (%chez-vector)
      (begin
        (%guard-count (car arguments))
        (unless (%usize? (car arguments)) (%raise-contract "length should be an integer"))
        (%chez-make-vector (car arguments) (if (pair? (cdr arguments)) (cadr arguments) 0)))))

(define (vector-copy . arguments)
  (when (null? arguments) (%raise-arity "vector_copy expects at least 1 arguments, found: 0"))
  (let ([v (car arguments)])
    (unless (%any-vector? v)
      (%raise-type (string-append "vector-copy expected a vector, found: " (%written v))))
    (let ([items (%slice-list (%elements v) (cdr arguments))])
      (if (%mvec? v) (%mvec-from-list items) (%chez-list->vector items)))))

(define (vector-append . vectors)
  (for-each (lambda (v)
              (unless (%any-vector? v)
                (%raise-type (string-append "vector-append expects only vectors, found: "
                                            (%written v)))))
            vectors)
  (let ([items (apply %chez-append (%chez-map %elements vectors))])
    (if (and (pair? vectors) (%mvec? (car vectors))) (%mvec-from-list items) (%chez-list->vector items))))

(define vector-fill!
  (%builtin got "vector-fill!" (v value)
    (unless (%any-vector? v) (%not-a "vector-fill!" v "mutable vector"))
    (let ([buffer (%vector-buffer v)])
      (let loop ([i 0])
        (when (< i (%vector-count v)) (%chez-vector-set! buffer i value) (loop (+ i 1)))))))

(define vector-swap!
  (%builtin got "vector-swap!" (v i j)
    (%vector-index "vector-swap!" v i)
    (%vector-index "vector-swap!" v j)
    (%vector-swap! (%vector-buffer v) i j)))

(define vector-copy!
  (%builtin got "vector-copy!" (v at source)
    (unless (%any-vector? v) (%not-a "vector-copy!" v "mutable vector"))
    (let loop ([items (%elements source)] [i at])
      (unless (null? items)
        (%vector-index "vector-copy!" v i)
        (%chez-vector-set! (%vector-buffer v) i (car items))
        (loop (cdr items) (+ i 1))))))

(define immutable-vector-copy
  (%builtin got "immutable-vector-copy" (v)
    (unless (%chez-vector? v) (%not-a "immutable-vector-copy" v "vector"))
    (%chez-list->vector (%chez-vector->list v))))

(define (immutable-vector-append . vectors)
  (for-each (lambda (v)
              (unless (%chez-vector? v)
                (%raise-conversion (string-append "Cannot convert steel value: " (%written v)
                                                  " to steel vector"))))
            vectors)
  (%chez-list->vector (apply %chez-append (%chez-map %chez-vector->list vectors))))

(define (%immutable-only who v)
  (unless (%chez-vector? v)
    (%raise-type (string-append who " expected an immutable vector, found: " (%debug v)))))

(define immutable-vector-push
  (%builtin got "immutable-vector-push" (v value)
    (unless (%any-vector? v)
      (%raise-type (string-append "immutable-vector-push expected either a mutable or immutable "
                                  "vector, found: " (%debug v))))
    (%chez-list->vector (%chez-append (%elements v) (list value)))))

(define vector-push-front
  (%builtin got "vector-push-front" (v value)
    (%immutable-only "vector-push-front" v)
    (%chez-list->vector (%chez-cons value (%chez-vector->list v)))))

(define immutable-vector-set
  (%builtin got "immutable-vector-set" (v i value)
    (unless (%usize? i) (%expected-number "immutable-vector-set" i))
    (%immutable-only "immutable-vector-set" v)
    (let ([copy (%chez-list->vector (%chez-vector->list v))])
      (%chez-vector-set! copy i value)
      copy)))

(define immutable-vector-take
  (%builtin got "immutable-vector-take" (v n)
    (%immutable-only "immutable-vector-take" v)
    (%chez-list->vector (take (%chez-vector->list v) n))))

(define immutable-vector-drop
  (%builtin got "immutable-vector-drop" (v n)
    (%immutable-only "immutable-vector-drop" v)
    (%chez-list->vector (list-drop (%chez-vector->list v) n))))

(define immutable-vector-rest
  (%builtin got "immutable-vector-rest" (v)
    (unless (%chez-vector? v)
      (%raise-type (string-append "immutable-vector-rest expected either an immutable vector, "
                                  "found: " (%debug v))))
    (if (zero? (%chez-vector-length v)) v (%chez-list->vector (cdr (%chez-vector->list v))))))

;; The older vector functions (vectors.rs `vec_*`).
(define push (%builtin exactly "vec_push" (v value) (%chez-vector value v)))

(define push-front
  (%builtin exactly "vec_cons" (value v) (%chez-vector value v)))

(define pop-front
  (%builtin exactly "vec_car" (v)
    (if (%any-vector? v)
        (if (zero? (%vector-count v))
            (%raise-generic "pop-front expects a non-empty vector")
            (%vector-at v 0))
        (%raise-type (string-append "pop-front expects a vector, given: " (%written v))))))

(define vec-rest
  (%builtin exactly "vec_cdr" (v)
    (if (%any-vector? v)
        (%chez-list->vector (if (zero? (%vector-count v)) '() (cdr (%elements v))))
        (%raise-type (string-append "vec-rest expects a vector, given: " (%written v))))))

(define (vec-append . vectors)
  (if (for-all %any-vector? vectors)
      (%chez-list->vector (apply %chez-append (%chez-map %elements vectors)))
      (%raise-type "expected a list")))

(define (range-vec . arguments)
  (for-each %guard-count (if (> (length arguments) 2) (list (car arguments) (cadr arguments)) arguments))
  (apply %range-vec arguments))

(define %range-vec
  (%builtin exactly "vec_range" (lower upper)
    (unless (and (%isize? lower) (%isize? upper)) (%raise-type "range expected number"))
    (%chez-list->vector (range lower upper))))

;; `null?` is true of the empty list only.
(define null? (%builtin exactly "list_vec_null" (value) (%chez-eq? value '())))

;; Bytevectors.
(define (%bytes-value who value)
  (cond
    [(and (%isize? value) (<= 0 value 255)) value]
    [(%isize? value)
     (%raise-conversion (string-append "Unable to convert isize to u8: " (%count value)))]
    [else (%raise-conversion (string-append "Unable to convert steelval to u8: " (%written value)))]))

(define (bytes . items) (u8-list->bytevector (%map-in-order (lambda (b) (%bytes-value "bytes" b)) items)))
(define bytevector bytes)

(define (%check-bytes who value)
  (unless (%chez-bytevector? value)
    (%raise-type (string-append who ": Cannot convert value to bytevector: " (%written value)))))

(define (%check-bytes-mut who value)
  (unless (%chez-bytevector? value)
    (%raise-type (string-append who ": Cannot convert steel value: " (%written value)
                                " to bytevector"))))

(define bytes? (%builtin got "bytes?" (value) (%chez-bytevector? value)))
(define bytevector? bytes?)
(define byte? (%builtin got "byte?" (value) (and (%isize? value) (<= 0 value 255))))

(define bytes-length
  (%builtin got "bytes-length" (b) (%check-bytes "bytes-length" b) (bytevector-length b)))
(define bytevector-length bytes-length)

(define bytes-ref
  (%builtin got "bytes-ref" (b i)
    (%check-bytes "bytes-ref" b)
    (unless (%usize? i) (%expected-number "bytes-ref" i))
    (if (< i (bytevector-length b))
        (bytevector-u8-ref b i)
        (%raise-generic (string-append "index out of bounds: index: " (%count i)
                                       " of byte vector ["
                                       (%join (%chez-map %count (bytevector->u8-list b)) ", ")
                                       "]")))))
(define bytevector-u8-ref bytes-ref)

(define bytes-set!
  (%builtin got "bytes-set!" (b i value)
    (%check-bytes-mut "bytes-set!" b)
    (unless (%usize? i) (%expected-number "bytes-set!" i))
    (if (< i (bytevector-length b))
        (bytevector-u8-set! b i (%bytes-value "bytes-set!" value))
        (%raise-generic (string-append "index out of bounds: index: " (%count i)
                                       " of byte vector ["
                                       (%join (%chez-map %count (bytevector->u8-list b)) ", ")
                                       "]")))))
(define bytevector-u8-set! bytes-set!)

(define (%bytes-range who b range)
  (let* ([n (bytevector-length b)]
         [start (if (pair? range) (car range) 0)]
         [end (if (and (pair? range) (pair? (cdr range))) (cadr range) n)])
    (for-each (lambda (i) (unless (%usize? i) (%expected-number who i))) (list start end))
    (u8-list->bytevector (%slice-list (bytevector->u8-list b) (list start end)))))

(define (bytes-copy . arguments)
  (%required "bytes-copy" 1 arguments)
  (%check-bytes "bytes-copy" (car arguments))
  (%bytes-range "bytes-copy" (car arguments) (cdr arguments)))
(define bytevector-copy bytes-copy)

(define (bytes-append . items)
  (for-each (lambda (b)
              (unless (%chez-bytevector? b)
                (%raise-conversion (string-append "Cannot convert value to bytevector: "
                                                  (%written b)))))
            items)
  (u8-list->bytevector (apply %chez-append (%chez-map bytevector->u8-list items))))
(define bytevector-append bytes-append)

(define bytes->list
  (%builtin got "bytes->list" (b) (%check-bytes "bytes->list" b) (bytevector->u8-list b)))

(define list->bytes
  (%builtin got "list->bytes" (lst)
    (unless (list? lst)
      (%raise-type "list->bytes: Could not convert SteelVal list to Vector of values"))
    (u8-list->bytevector (%map-in-order (lambda (b) (%bytes-value "list->bytes" b)) lst))))

(define (make-bytes . arguments)
  (%required "make-bytes" 1 arguments)
  (%guard-count (car arguments))
  (unless (%usize? (car arguments)) (%expected-number "make-bytes" (car arguments)))
  (%chez-make-bytevector (car arguments)
                         (if (pair? (cdr arguments)) (%bytes-value "make-bytes" (cadr arguments)) 0)))
(define make-bytevector make-bytes)

(define (%bytes->string who)
  (lambda arguments
    (%required who 1 arguments)
    (%check-bytes who (car arguments))
    (let ([b (%bytes-range who (car arguments) (cdr arguments))])
      (guard (c [#t (%raise-conversion "bytevector contains malformed UTF-8")])
        (%strict-utf8->string b)))))

;; UTF-8 decoding that refuses malformed input, as Rust's `String::from_utf8` does.
(define (%strict-utf8->string b)
  (let ([text (%chez-utf8->string b)])
    (if (bytevector=? (%chez-string->utf8 text) b)
        text
        (raise 'malformed))))

(define bytes->string/utf8 (%bytes->string "bytes->string/utf8"))
(define utf8->string bytes->string/utf8)
