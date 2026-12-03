;; builtins.ss: the rest of Steel's cell-callable builtins outside its collections: identity
;; and equality, options and results, streams, time, the platform constants, and the
;; introspection a cell can do on a function (steel-core 0.8.3 src/primitives/{time,meta_ops,
;; streams}.rs, steel-core 0.8.3 src/scheme/modules/{option,result}.scm).
;;
;; `time/sleep-ms` waits in the host (`%host-sleep`, src/kernel/scheme/chez/mod.rs), which
;; returns early when the cell is stopped.

(define %chez-eq? eq?)
(define %chez-eqv? eqv?)
(define %chez-char? char?)

;; Steel's `eq?` compares numbers by value and other values by identity, and its compiler
;; keeps one copy of equal string constants: two literal strings with the same text are
;; `eq?`. A literal string is immutable here, a string built at run time is not.
(define (%eq? a b)
  (cond
    [(%chez-eq? a b) #t]
    [(number? a) (%chez-eqv? a b)]
    [(and (string? a) (string? b) (immutable-string? a) (immutable-string? b)) (string=? a b)]
    [else #f]))

(define eq? (%builtin got "eq?" (a b) (%eq? a b)))
(define eqv? (%builtin got "eqv?" (a b) (or (%eq? a b) (%chez-eqv? a b))))

;; Identity.
(define bool? (%builtin got "bool?" (v) (boolean? v)))
(define function? (%builtin got "function?" (v) (procedure? v)))
(define (atom? . arguments)
  (and (pair? arguments) (not (pair? (car arguments)))
       (not (null? (car arguments)))))
(define struct? (%builtin got "struct?" (v) (%struct? v)))
(define continuation? (lambda (v) #f))
(define (future? . arguments) #f)
(define TypeId? (%builtin got "TypeId?" (v) #f))
(define would-block-object? (%builtin got "would-block-object?" (v) #f))

;; Options and results: Steel's transparent structs `Some`, `None`, `Ok` and `Err`.
(define (%steel-struct name fields)
  (let* ([made (%define-struct name fields #f #t)]
         [label (symbol->string name)]
         [constructor (car made)]
         [predicate (cadr made)])
    (list (case-lambda
            [arguments
             (if (= (length arguments) (length fields))
                 (apply constructor arguments)
                 (%raise-arity (%arity-text 'found label (length fields) (length arguments))))])
          (%builtin one (string-append label "?") (value) (predicate value))
          (%chez-map (lambda (accessor)
                       (case-lambda
                         [(instance) (accessor instance)]
                         [arguments (%raise-arity "struct-ref expected one argument")]))
                     (caddr made)))))

(define %option-some (%steel-struct 'Some '(value)))
(define Some (car %option-some))
(define Some? (cadr %option-some))
(define Some->value (car (caddr %option-some)))
(define %option-none (%steel-struct 'None '()))
(define None (car %option-none))
(define None? (cadr %option-none))
(define %result-ok (%steel-struct 'Ok '(value)))
(define Ok (car %result-ok))
(define Ok? (cadr %result-ok))
(define Ok->value (car (caddr %result-ok)))
(define %result-err (%steel-struct 'Err '(value)))
(define Err (car %result-err))
(define Err? (cadr %result-err))
(define Err->value (car (caddr %result-err)))

;; Streams (streams.rs): a value and the thunk of the rest, or the empty stream.
(define-record-type (%stream %make-stream %stream?)
  (fields first thunk))

(define empty-stream (%make-stream #f #f))

(define (stream-cons . arguments)
  (cond
    [(not (= (length arguments) 2)) (%raise-arity "stream-cons requires 2 argments")]
    [(not (procedure? (cadr arguments)))
     (%raise-type "stream-cons takes a function in the second position")]
    [else (%make-stream (car arguments) (cadr arguments))]))

(define (stream-empty? . arguments)
  (cond
    [(not (= (length arguments) 1)) (%raise-arity "stream-empty takes 1 argument")]
    [(not (%stream? (car arguments))) (%raise-type "stream-empty? takes a stream")]
    [else (eq? (car arguments) empty-stream)]))

(define (stream-car . arguments)
  (cond
    [(not (= (length arguments) 1)) (%raise-arity "stream-car takes 1 argument")]
    [(not (%stream? (car arguments))) (%raise-type "stream-car takes a stream")]
    [else (%stream-first (car arguments))]))

(%printer-extend! %stream? (lambda (s mode recur) "#<stream>"))

;; Time (time.rs). The clock is read through Chez's `current-time`.
(define (%now-nanoseconds)
  (let ([t (current-time)])
    (+ (* (time-second t) 1000000000) (time-nanosecond t))))

(define current-inexact-milliseconds
  (%builtin got "current-inexact-milliseconds" () (inexact (/ (%now-nanoseconds) 1000000))))
(define current-milliseconds
  (%builtin got "current-milliseconds" () (quotient (%now-nanoseconds) 1000000)))
(define current-second
  (%builtin got "current-second" () (quotient (%now-nanoseconds) 1000000000)))

;; `Instant`, `SystemTime` and `Duration`, by the nanoseconds they hold.
(define-record-type (%instant %make-instant %instant?) (fields nanos))
(define-record-type (%system-time %make-system-time %system-time?) (fields nanos))
(define-record-type (%duration %make-duration %duration?) (fields nanos))

(%printer-extend! %instant? (lambda (v mode recur) "#<std::time::Instant>"))
(%printer-extend! %system-time? (lambda (v mode recur) "#<std::time::SystemTime>"))
(%printer-extend! %duration? (lambda (v mode recur) "#<std::time::Duration>"))

(define instant/now (%builtin got "instant/now" () (%make-instant (%now-nanoseconds))))
(define system-time/now (%builtin got "system-time/now" () (%make-system-time (%now-nanoseconds))))

;; A value of another of these native types is named by its type; any other value is not
;; one of them at all.
(define (%check-record who ok? value type)
  (unless (ok? value)
    (%raise-type
      (string-append who ": Type Mismatch: Type of SteelVal: "
                     (if (or (%instant? value) (%system-time? value) (%duration? value)
                             (%naive-date? value))
                         (string-append (%written value) ", did not match the given type: " type)
                         (string-append (%debug value)
                                        " did not match the given type, expecting opaque struct: "
                                        type))))))

(define instant/elapsed
  (%builtin got "instant/elapsed" (i)
    (%check-record "instant/elapsed" %instant? i "std::time::Instant")
    (%make-duration (- (%now-nanoseconds) (%instant-nanos i)))))

(define duration-since
  (%builtin got "duration-since" (later earlier)
    (%check-record "duration-since" %instant? later "std::time::Instant")
    (%check-record "duration-since" %instant? earlier "std::time::Instant")
    (%make-duration (max 0 (- (%instant-nanos later) (%instant-nanos earlier))))))

(define system-time-duration-since
  (%builtin got "system-time-duration-since" (later earlier)
    (%check-record "system-time-duration-since" %system-time? later "std::time::SystemTime")
    (%check-record "system-time-duration-since" %system-time? earlier "std::time::SystemTime")
    (%make-duration (max 0 (- (%system-time-nanos later) (%system-time-nanos earlier))))))

(define (%system-time-compare label compare)
  (%builtin got label (a b)
    (%check-record label %system-time? a "std::time::SystemTime")
    (%check-record label %system-time? b "std::time::SystemTime")
    (compare (%system-time-nanos a) (%system-time-nanos b))))

(define system-time<? (%system-time-compare "system-time<?" %chez-<))
(define system-time<= (%system-time-compare "system-time<=" %chez-<=))
(define system-time>? (%system-time-compare "system-time>?" %chez->))
(define system-time>= (%system-time-compare "system-time>=" %chez->=))

(define (%duration-in label divisor)
  (%builtin got label (d)
    (%check-record label %duration? d "core::time::Duration")
    (quotient (%duration-nanos d) divisor)))

(define duration->nanos (%duration-in "duration->nanos" 1))
(define duration->micros (%duration-in "duration->micros" 1000))
(define duration->millis (%duration-in "duration->millis" 1000000))
(define duration->seconds (%duration-in "duration->seconds" 1000000000))

;; Rust's `{:?}` of a `Duration`: the largest unit that keeps a whole part, with the fraction
;; that is not zero (`1.5s`, `250ms`, `12.003µs`, `7ns`).
(define duration->string
  (%builtin got "duration->string" (d)
    (%check-record "duration->string" %duration? d "core::time::Duration")
    (let* ([nanos (%duration-nanos d)]
           [unit (cond [(>= nanos 1000000000) '(1000000000 . "s")]
                       [(>= nanos 1000000) '(1000000 . "ms")]
                       [(>= nanos 1000) '(1000 . "µs")]
                       [else '(1 . "ns")])]
           [whole (quotient nanos (car unit))]
           [fraction (remainder nanos (car unit))]
           [digits (let ([text (%chez-number->string (+ (car unit) fraction))])
                     (%trim-end-zeros (substring text 1 (string-length text))))])
      (string-append (%chez-number->string whole)
                     (if (string=? digits "") "" (string-append "." digits))
                     (cdr unit)))))

(define (%trim-end-zeros text)
  (let loop ([end (string-length text)])
    (if (and (> end 0) (char=? (string-ref text (- end 1)) #\0))
        (loop (- end 1))
        (substring text 0 end))))

;; The local date (chrono's `NaiveDate`).
(define-record-type (%naive-date %make-naive-date %naive-date?) (fields year month day))
(%printer-extend! %naive-date? (lambda (v mode recur) "#<chrono::naive::date::NaiveDate>"))

(define naive-current-date-local
  (%builtin got "naive-current-date-local" ()
    (let ([date (current-date)])
      (%make-naive-date (date-year date) (date-month date) (date-day date)))))

(define (%date-field label accessor)
  (%builtin got label (d)
    (%check-record label %naive-date? d "chrono::naive::date::NaiveDate")
    (accessor d)))

(define naive-date-year (%date-field "naive-date-year" %naive-date-year))
(define naive-date-month (%date-field "naive-date-month" %naive-date-month))
(define naive-date-day (%date-field "naive-date-day" %naive-date-day))

;; `time/sleep-ms` (src/kernel/scheme/limits.rs `sleep`): a count of milliseconds, waited out
;; in the host until the cell is stopped.
(define (time/sleep-ms . arguments)
  (let ([ms (and (= (length arguments) 1) (car arguments))])
    (unless (and ms (real? ms) (not (nan? ms)) (>= ms 0) (or (exact? ms) (inexact? ms))
                 (or (%isize? ms) (inexact? ms)))
      (%raise-type "time/sleep-ms takes a count of milliseconds"))
    ;; The host answers "stopped" when the cell was stopped during the wait: the cell then
    ;; spins until its engine slice ends it, as a stopped cell ends.
    (when (string=? (%host-sleep (%chez-number->string
                                   (if (exact? ms) ms (exact (floor (min ms 1e18))))))
                    "stopped")
      (let spin () (spin)))
    %void))

;; The platform the kernel runs on is defined after this file, from Rust's constants (mod.rs
;; `with_hosts`): `current-os!`, `path-separator`, `target-arch!`, `platform-dll-prefix!` and
;; `platform-dll-extension!`.
(define feature-dylib-build? (%builtin got "feature-dylib-build?" () #f))

;; A function's name: a builtin's, as its printed form names it.
(define function-name
  (%builtin got1 "function-name" (f)
    (let ([name (and (procedure? f) (hashtable-ref %procedure-names f #f))])
      (if (and name (> (string-length name) 12) (string=? (substring name 0 11) "#<function:"))
          (substring name 11 (- (string-length name) 1))
          #f))))

;; How many arguments procedure `f` takes when that number is fixed, else #f: the kernel's
;; miniKanren (logic/kanren.scm) makes one logic variable per parameter of the lambda it is
;; given. Steel's own `function-arity` is not provided (unimplemented.txt), so no cell reaches it.
(define (%procedure-fixed-arity f)
  (let ([mask (procedure-arity-mask f)])
    (and (> mask 0)
         (= (bitwise-and mask (- mask 1)) 0)
         (- (bitwise-length mask) 1))))

;; `value->string`: the value as `{:?}` shows it.
(define value->string (%builtin got1 "value->string" (v) (%debug v)))

(define %chez-box box)
(define box (%builtin exactly "make_mutable_box" (value) (%chez-box value)))

(define (char? . arguments) (and (= (length arguments) 1) (%chez-char? (car arguments))))

(define %chez-exact? exact?)
(define %chez-inexact? inexact?)
(define exact? (%builtin got "exact?" (x) (and (number? x) (%chez-exact? x))))
(define inexact? (%builtin got "inexact?" (x) (and (number? x) (%chez-inexact? x))))

;; Applying what is not a procedure in tail position, as `force` and `call/cc` do.
(define (%tail-call-error value)
  (%steel-raise 'BadSyntax
                (string-append "TailCall - Application not a procedure or function type\n"
                               "                    not supported: " (%written value))))

;; A promise of Chez's `delay` is a procedure, as Steel's is a thunk.
(define (force promise) (if (procedure? promise) (promise) (%tail-call-error promise)))

(define %chez-call/cc call/cc)
(define (call/cc f) (if (procedure? f) (%chez-call/cc f) (%tail-call-error f)))
(define call-with-current-continuation call/cc)

(define %chez-dynamic-wind dynamic-wind)
(define (dynamic-wind before thunk after)
  (for-each (lambda (f)
              (unless (procedure? f)
                (%steel-raise 'BadSyntax
                              (string-append "Function application not a procedure or function "
                                             "type not supported: " (%written f)))))
            (list before thunk after))
  (%chez-dynamic-wind before thunk after))

(define (raise-error . arguments)
  (if (and (pair? arguments) (%steel-error? (car arguments)))
      (raise (car arguments))
      (%raise-conversion
        (string-append "Type Mismatch: Type of SteelVal: "
                       (if (pair? arguments) (%debug (car arguments)) "")
                       " did not match the given type, expecting opaque struct: "
                       "steel::rerrs::SteelErr"))))

(define error! error)

(define exact-integer? (%builtin got "exact-integer?" (x) (and (integer? x) (exact? x))))

(define struct->list
  (%builtin got "struct->list" (s)
    (if (%struct? s)
        (%chez-map (lambda (v) (if (box? v) (unbox v) v)) (%chez-vector->list (%struct-values s)))
        (%raise-type (string-append "struct->list: Cannot convert value to struct: "
                                    (%written s))))))

;; A cell's string literals: Steel's compiler keeps one constant per text, so two literal
;; strings with the same text are one value (`eq?`). Each literal becomes the session's one
;; immutable string with its text before the form is evaluated.
(define %literal-strings (make-hashtable string-hash string=?))

(define (%intern-literal text)
  (or (hashtable-ref %literal-strings text #f)
      (let ([interned (string->immutable-string text)])
        (hashtable-set! %literal-strings interned interned)
        interned)))

(define (%intern-literals datum)
  (cond
    [(string? datum) (%intern-literal datum)]
    [(pair? datum)
     (let ([head (%intern-literals (car datum))] [tail (%intern-literals (cdr datum))])
       (if (and (eq? head (car datum)) (eq? tail (cdr datum))) datum (%chez-cons head tail)))]
    [(%chez-vector? datum)
     (let ([items (%chez-map %intern-literals (%chez-vector->list datum))])
       (%chez-list->vector items))]
    [else datum]))

(set! %cell-form %intern-literals)

;; Steel's own lowering of keyword arguments, callable (lists.rs `plist-*`): the procedures
;; define.ss's lowered functions use, under Steel's names and argument checks.
(define plist-get
  (%builtin got "plist-get" (lst key)
    (%check-list "plist-get" lst)
    (let ([found (memq key lst)])
      (cond
        [(not found) (%raise-generic (string-append "Key not found: " (%written key)))]
        [(null? (cdr found)) (%raise-generic (string-append "Missing value for key: "
                                                            (%written key)))]
        [else (cadr found)]))))

(define plist-try-get
  (%builtin got "plist-try-get" (lst key default)
    (%check-list "plist-try-get" lst)
    (%plist-try-get lst key default)))

(define plist-get-kwarg
  (%builtin got "plist-get-kwarg" (lst key function)
    (%check-list "plist-get-kwarg" lst)
    (%plist-get-kwarg lst key function)))

(define plist-get-positional-arg
  (%builtin got "plist-get-positional-arg" (lst index)
    (%check-list "plist-get-positional-arg" lst)
    (%plist-get-positional-arg lst (%usize-wrap "plist-get-positional-arg" index))))

(define plist-get-positional-arg-list
  (%builtin got "plist-get-positional-arg-list" (lst index)
    (%check-list "plist-get-positional-arg-list" lst)
    (%plist-get-positional-arg-list lst (%usize-wrap "plist-get-positional-arg-list" index))))

(define plist-try-get-positional-arg
  (%builtin got "plist-try-get-positional-arg" (lst index default)
    (%check-list "plist-try-get-positional-arg" lst)
    (%plist-try-get-positional-arg lst (%usize-wrap "plist-try-get-positional-arg" index)
                                   default)))

(define plist-validate-args
  (%builtin got "plist-validate-args" (lst required-keywords required-positional
                                       optional-keywords optional-positional rest?)
    (%check-list "plist-validate-args" lst)
    (%plist-validate-args lst required-keywords required-positional optional-keywords
                          optional-positional rest?)))

;; Boxes: a strong box is a box; a weak box holds its value as long as anything else does,
;; which in a cell is as long as the box is reachable, so it is a box too.
(define box-strong (%builtin got "box-strong" (value) (%chez-box value)))
(define unbox-strong (%builtin got "unbox-strong" (b) (unbox b)))
(define set-strong-box! (%builtin got "set-strong-box!" (b value) (set-box! b value)))
(define make-weak-box (%builtin got "make-weak-box" (value) (%chez-box value)))
(define weak-box-value (%builtin got "weak-box-value" (b) (unbox b)))

;; `assert!`: void for a true value. (Steel's panics its engine on a false one; here the cell
;; ends with an error.)
(define (assert! value)
  (if value %void (%raise-generic "Value given not true!")))

;; `(call-with-exception-handler handler thunk)`: the thunk's value, or the handler's for the
;; error it raised.
(define call-with-exception-handler
  (%builtin exactly "call-with-exception-handler" (handler thunk)
    (guard (condition [#t (handler (%as-steel-error condition))])
      (thunk))))

;; The span arguments of Steel's span-carrying raises are where the error came from; a cell
;; has no spans, so they are ignored.
(define (error-with-span . arguments)
  (when (< (length arguments) 2)
    (%raise-arity "error-with-span expects at least 2 arguments - the span and the error message"))
  (apply error (cdr arguments)))

(define (raise-error-with-span . arguments)
  (when (< (length arguments) 2)
    (%raise-arity
      "raise-error-with-span expects at least 2 arguments - the error object and the span"))
  (raise-error (car arguments)))
