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
;; R6RS's vector procedures take either vector and raise Chez's errors for anything else
;; (`Exception in vector-ref: 5 is not a valid index for #(1 2)`).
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

;; A growable vector prints as the vector of its elements.
(%printer-extend! %mvec?
  (lambda (v mode recur) (recur (%chez-list->vector (%mvec->list v)) mode)))

;; Steel's `equal?` compares a mutable vector by its elements, with either vector; as a hash
;; key it hashes apart from an immutable one (hash.ss).
(%equal-extend! %mvec? (lambda (v) (%chez-list->vector (%mvec->list v))) 37)

(define (vector . items) (%chez-list->vector items))
(define (mutable-vector . items) (%mvec-from-list items))
(define (immutable-vector . items) (%chez-list->vector items))
(define vector-immutable immutable-vector)

(define (vector? v) (%any-vector? v))
(define (mutable-vector? . arguments) (and (pair? arguments) (%mvec? (car arguments))))
(define (immutable-vector? . arguments) (and (pair? arguments) (%chez-vector? (car arguments))))

(define (%mutable-only who v)
  (unless (%mvec? v) (%not-a who v "mutable vector")))

(define (vector-length v)
  (if (%any-vector? v) (%vector-count v) (%not-a 'vector-length v "vector")))

(define (vector-ref v i)
  (unless (%any-vector? v) (%not-a 'vector-ref v "vector"))
  (unless (and (%isize? i) (<= 0 i) (< i (%vector-count v)))
    (%raise-type 'vector-ref "~s is not a valid index for ~s" i v))
  (%vector-at v i))

(define (%mvec-index who v i)
  (%mutable-only who v)
  (%vector-index who v i))

;; An index into either vector, for a procedure that writes it.
(define (%vector-index who v i)
  (unless (%any-vector? v) (%not-a who v "vector"))
  (unless (and (%isize? i) (<= 0 i) (< i (%vector-count v)))
    (%raise-type who "~s is not a valid index for ~s" i v)))

;; The Chez vector that holds either vector's elements from index 0.
(define (%vector-buffer v) (if (%mvec? v) (%mvec-buffer v) v))

(define (vector-set! v i value)
  (%vector-index 'vector-set! v i)
  (%chez-vector-set! (%vector-buffer v) i value))

(define (mut-vector-ref v i)
  (%mvec-index 'mut-vector-ref v i)
  (%chez-vector-ref (%mvec-buffer v) i))

(define (mut-vec-len v) (%mutable-only 'mut-vec-len v) (%mvec-count v))

(define (vector-push! v value)
  (%mutable-only 'vector-push! v)
  (%mvec-push! v value))

(define (vector-append! v other)
  (%mutable-only 'vector-append! v)
  (for-each (lambda (x) (%mvec-push! v x)) (%elements other)))

(define (mutable-vector-pop! v)
  (%mutable-only 'mutable-vector-pop! v)
  (if (zero? (%mvec-count v))
      #f
      (let ([count (- (%mvec-count v) 1)])
        (%mvec-count-set! v count)
        (%chez-vector-ref (%mvec-buffer v) count))))

(define (mutable-vector->clear v)
  (%mutable-only 'mutable-vector->clear v)
  (%mvec-count-set! v 0)
  (%mvec-buffer-set! v (%chez-make-vector 0)))

(define (mutable-vector->list v . range)
  (%mutable-only 'mutable-vector->list v)
  (%slice-list (%mvec->list v) range))

(define (immutable-vector->list v . range)
  (unless (%chez-vector? v) (%not-a 'immutable-vector->list v "vector"))
  (%slice-list (%chez-vector->list v) range))

;; The items from `start` to `end` of the optional range arguments.
(define (%slice-list items range)
  (let* ([start (if (pair? range) (car range) 0)]
         [end (if (and (pair? range) (pair? (cdr range))) (cadr range) (length items))])
    (let loop ([items (list-tail items start)] [n (- end start)])
      (if (or (<= n 0) (null? items)) '() (%chez-cons (car items) (loop (cdr items) (- n 1)))))))

(define (%chars->string who items)
  (for-each (lambda (c) (unless (char? c) (%not-a who c "character"))) items)
  (list->string items))

(define (mutable-vector->string v)
  (%mutable-only 'mutable-vector->string v)
  (%chars->string 'mutable-vector->string (%mvec->list v)))

(define (immutable-vector->string v)
  (unless (%chez-vector? v) (%not-a 'immutable-vector->string v "vector"))
  (%chars->string 'immutable-vector->string (%chez-vector->list v)))

(define (vector->string v)
  (unless (%any-vector? v) (%not-a 'vector->string v "vector"))
  (%chars->string 'vector->string (%elements v)))

;; `(make-vector n [fill])`: Chez's, behind the count guard, filled with 0 by default.
(define make-vector
  (case-lambda
    [(n) (make-vector n 0)]
    [(n fill) (%guard-count n) (%chez-make-vector n fill)]))

(define make-immutable-vector
  (case-lambda
    [() (%chez-vector)]
    [(n) (make-vector n 0)]
    [(n fill) (make-vector n fill)]))

(define (vector-copy v . range)
  (unless (%any-vector? v) (%not-a 'vector-copy v "vector"))
  (let ([items (%slice-list (%elements v) range)])
    (if (%mvec? v) (%mvec-from-list items) (%chez-list->vector items))))

(define (vector-append . vectors)
  (for-each (lambda (v) (unless (%any-vector? v) (%not-a 'vector-append v "vector"))) vectors)
  (let ([items (apply %chez-append (%chez-map %elements vectors))])
    (if (and (pair? vectors) (%mvec? (car vectors))) (%mvec-from-list items) (%chez-list->vector items))))

(define (vector-fill! v value)
  (unless (%any-vector? v) (%not-a 'vector-fill! v "vector"))
  (let ([buffer (%vector-buffer v)])
    (let loop ([i 0])
      (when (< i (%vector-count v)) (%chez-vector-set! buffer i value) (loop (+ i 1))))))

(define (vector-swap! v i j)
  (%vector-index 'vector-swap! v i)
  (%vector-index 'vector-swap! v j)
  (%vector-swap! (%vector-buffer v) i j))

(define (vector-copy! v at source)
  (unless (%any-vector? v) (%not-a 'vector-copy! v "vector"))
  (let loop ([items (%elements source)] [i at])
    (unless (null? items)
      (%vector-index 'vector-copy! v i)
      (%chez-vector-set! (%vector-buffer v) i (car items))
      (loop (cdr items) (+ i 1)))))

(define (immutable-vector-copy v)
  (%immutable-only 'immutable-vector-copy v)
  (%chez-list->vector (%chez-vector->list v)))

(define (immutable-vector-append . vectors)
  (for-each (lambda (v) (%immutable-only 'immutable-vector-append v)) vectors)
  (%chez-list->vector (apply %chez-append (%chez-map %chez-vector->list vectors))))

(define (%immutable-only who v)
  (unless (%chez-vector? v) (%not-a who v "vector")))

(define (immutable-vector-push v value)
  (unless (%any-vector? v) (%not-a 'immutable-vector-push v "vector"))
  (%chez-list->vector (%chez-append (%elements v) (list value))))

(define (vector-push-front v value)
  (%immutable-only 'vector-push-front v)
  (%chez-list->vector (%chez-cons value (%chez-vector->list v))))

(define (immutable-vector-set v i value)
  (%immutable-only 'immutable-vector-set v)
  (%vector-index 'immutable-vector-set v i)
  (let ([copy (%chez-list->vector (%chez-vector->list v))])
    (%chez-vector-set! copy i value)
    copy))

(define (immutable-vector-take v n)
  (%immutable-only 'immutable-vector-take v)
  (%chez-list->vector (take (%chez-vector->list v) n)))

(define (immutable-vector-drop v n)
  (%immutable-only 'immutable-vector-drop v)
  (%chez-list->vector (list-drop (%chez-vector->list v) n)))

(define (immutable-vector-rest v)
  (%immutable-only 'immutable-vector-rest v)
  (if (zero? (%chez-vector-length v)) v (%chez-list->vector (cdr (%chez-vector->list v)))))

;; The older vector functions (vectors.rs `vec_*`).
(define (push v value) (%chez-vector value v))

(define (push-front value v) (%chez-vector value v))

(define (pop-front v)
  (unless (%any-vector? v) (%not-a 'pop-front v "vector"))
  (if (zero? (%vector-count v))
      (%raise-type 'pop-front "~s is empty" v)
      (%vector-at v 0)))

(define (vec-rest v)
  (unless (%any-vector? v) (%not-a 'vec-rest v "vector"))
  (%chez-list->vector (if (zero? (%vector-count v)) '() (cdr (%elements v)))))

(define (vec-append . vectors)
  (for-each (lambda (v) (unless (%any-vector? v) (%not-a 'vec-append v "vector"))) vectors)
  (%chez-list->vector (apply %chez-append (%chez-map %elements vectors))))

(define (range-vec . arguments)
  (for-each %guard-count (if (> (length arguments) 2) (list (car arguments) (cadr arguments)) arguments))
  (apply %range-vec arguments))

(define (%range-vec lower upper)
  (for-each (lambda (x) (unless (%isize? x) (%not-an-int 'range-vec x))) (list lower upper))
  (%chez-list->vector (range lower upper)))

;; Bytevectors.
(define (%bytes-value who value)
  (if (and (%isize? value) (<= 0 value 255))
      value
      (%raise-type who "~s is not an octet" value)))

(define (bytes . items)
  (u8-list->bytevector (%map-in-order (lambda (b) (%bytes-value 'bytes b)) items)))
(define bytevector bytes)

(define (%check-bytes who value)
  (unless (%chez-bytevector? value) (%not-a who value "bytevector")))

(define (bytes? value) (%chez-bytevector? value))
(define (byte? value) (and (%isize? value) (<= 0 value 255)))

(define (bytes-length b) (%check-bytes 'bytes-length b) (bytevector-length b))
(define bytevector-length bytes-length)

(define (bytes-ref b i)
  (%check-bytes 'bytes-ref b)
  (unless (and (%isize? i) (<= 0 i) (< i (bytevector-length b)))
    (%raise-type 'bytes-ref "~s is not a valid index for ~s" i b))
  (bytevector-u8-ref b i))
(define bytevector-u8-ref bytes-ref)

(define (bytes-set! b i value)
  (%check-bytes 'bytes-set! b)
  (unless (and (%isize? i) (<= 0 i) (< i (bytevector-length b)))
    (%raise-type 'bytes-set! "~s is not a valid index for ~s" i b))
  (bytevector-u8-set! b i (%bytes-value 'bytes-set! value)))
(define bytevector-u8-set! bytes-set!)

(define (%bytes-range who b range)
  (let* ([n (bytevector-length b)]
         [start (if (pair? range) (car range) 0)]
         [end (if (and (pair? range) (pair? (cdr range))) (cadr range) n)])
    (unless (and (%isize? start) (%isize? end) (<= 0 start end n))
      (%raise-type who "~s and ~s are not valid start/end indices for ~s" start end b))
    (u8-list->bytevector (%slice-list (bytevector->u8-list b) (list start end)))))

(define (bytes-copy b . range)
  (%check-bytes 'bytes-copy b)
  (%bytes-range 'bytes-copy b range))
(define bytevector-copy bytes-copy)

(define (bytes-append . items)
  (for-each (lambda (b) (%check-bytes 'bytes-append b)) items)
  (u8-list->bytevector (apply %chez-append (%chez-map bytevector->u8-list items))))
(define bytevector-append bytes-append)

(define (bytes->list b) (%check-bytes 'bytes->list b) (bytevector->u8-list b))

(define (list->bytes lst)
  (%check-list 'list->bytes lst)
  (u8-list->bytevector (%map-in-order (lambda (b) (%bytes-value 'list->bytes b)) lst)))

(define make-bytes
  (case-lambda
    [(n) (make-bytes n 0)]
    [(n fill)
     (%guard-count n)
     (%chez-make-bytevector n (%bytes-value 'make-bytes fill))]))
(define make-bytevector make-bytes)

(define (%bytes->string who)
  (lambda (b . range)
    (%check-bytes who b)
    (let ([b (%bytes-range who b range)])
      (guard (c [#t (%raise-type who "~s is not valid UTF-8" b)])
        (%strict-utf8->string b)))))

;; UTF-8 decoding that refuses malformed input, as Rust's `String::from_utf8` does.
(define (%strict-utf8->string b)
  (let ([text (%chez-utf8->string b)])
    (if (bytevector=? (%chez-string->utf8 text) b)
        text
        (raise 'malformed))))

(define bytes->string/utf8 (%bytes->string 'bytes->string/utf8))
(define utf8->string bytes->string/utf8)
