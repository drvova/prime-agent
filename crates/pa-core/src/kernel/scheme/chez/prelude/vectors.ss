;; vectors.ss: the R6RS vector and bytevector procedures, behind the kernel's guards, with the
;; optional start and end of R7RS's `vector-copy`, `bytevector-copy` and `utf8->string`.
;;
;; A vector is Chez's: a literal `#(1 2)`, `vector`, `make-vector`, `list->vector`. R6RS's
;; vector procedures raise Chez's errors for anything else
;; (`Exception in vector-ref: 5 is not a valid index for #(1 2)`). A bytevector is Chez's.

(define %chez-vector vector)
(define %chez-vector? vector?)
(define %chez-vector-ref vector-ref)
(define %chez-vector-set! vector-set!)
(define %chez-vector-length vector-length)

(define %chez-list->vector list->vector)
(define %chez-make-vector make-vector)
(define %chez-bytevector? bytevector?)
(define %chez-bytevector-copy bytevector-copy)
(define %chez-make-bytevector make-bytevector)
(define %chez-utf8->string utf8->string)
(define %chez-bytevector-length bytevector-length)
(define %chez-bytevector-u8-ref bytevector-u8-ref)
(define %chez-bytevector-u8-set! bytevector-u8-set!)

;; The items from `start` to `end` of the optional range arguments.
(define (%slice-list items range)
  (let* ([start (if (pair? range) (car range) 0)]
         [end (if (and (pair? range) (pair? (cdr range))) (cadr range) (length items))])
    (let loop ([items (list-tail items start)] [n (- end start)])
      (if (or (<= n 0) (null? items)) '() (%chez-cons (car items) (loop (cdr items) (- n 1)))))))

;; `(make-vector n [fill])`: Chez's, behind the count guard, filled with 0 by default.
(define make-vector
  (case-lambda
    [(n) (make-vector n 0)]
    [(n fill) (%guard-count n) (%chez-make-vector n fill)]))

(define (vector-copy v . range)
  (unless (%chez-vector? v) (%not-a 'vector-copy v "vector"))
  (%chez-list->vector (%slice-list (%chez-vector->list v) range)))

;; Bytevectors.

(define (%bytes-value who value)
  (if (and (%isize? value) (<= 0 value 255))
      value
      (%raise-type who "~s is not an octet" value)))

(define (%check-bytes who value)
  (unless (%chez-bytevector? value) (%not-a who value "bytevector")))

(define (bytevector-length b) (%check-bytes 'bytevector-length b) (%chez-bytevector-length b))

(define (bytevector-u8-ref b i)
  (%check-bytes 'bytevector-u8-ref b)
  (unless (and (%isize? i) (<= 0 i) (< i (%chez-bytevector-length b)))
    (%raise-type 'bytevector-u8-ref "~s is not a valid index for ~s" i b))
  (%chez-bytevector-u8-ref b i))

(define (bytevector-u8-set! b i value)
  (%check-bytes 'bytevector-u8-set! b)
  (unless (and (%isize? i) (<= 0 i) (< i (%chez-bytevector-length b)))
    (%raise-type 'bytevector-u8-set! "~s is not a valid index for ~s" i b))
  (%chez-bytevector-u8-set! b i (%bytes-value 'bytevector-u8-set! value)))

(define (%bytes-range who b range)
  (let* ([n (%chez-bytevector-length b)]
         [start (if (pair? range) (car range) 0)]
         [end (if (and (pair? range) (pair? (cdr range))) (cadr range) n)])
    (unless (and (%isize? start) (%isize? end) (<= 0 start end n))
      (%raise-type who "~s and ~s are not valid start/end indices for ~s" start end b))
    (u8-list->bytevector (%slice-list (bytevector->u8-list b) (list start end)))))

(define (bytevector-copy b . range)
  (%check-bytes 'bytevector-copy b)
  (%bytes-range 'bytevector-copy b range))

;; `(make-bytevector n [fill])`: Chez's, behind the count guard.
(define make-bytevector
  (case-lambda
    [(n) (make-bytevector n 0)]
    [(n fill)
     (%guard-count n)
     (%chez-make-bytevector n (%bytes-value 'make-bytevector fill))]))

;; UTF-8 decoding that refuses malformed input, as Rust's `String::from_utf8` does.
(define (%strict-utf8->string b)
  (let ([text (%chez-utf8->string b)])
    (if (bytevector=? (%chez-string->utf8 text) b)
        text
        (raise 'malformed))))

(define (utf8->string b . range)
  (%check-bytes 'utf8->string b)
  (let ([b (%bytes-range 'utf8->string b range)])
    (guard (c [#t (%raise-type 'utf8->string "~s is not valid UTF-8" b)])
      (%strict-utf8->string b))))
