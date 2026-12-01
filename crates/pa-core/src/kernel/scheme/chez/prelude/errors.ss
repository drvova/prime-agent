;; errors.ss: Steel's error model (vendor/steel-core/src/rerrs.rs).
;;
;; A Steel error is a kind and a message; it prints, and a cell that ends with it shows it, as
;; `Error: <Kind>: <message>`. Here it is the record `%steel-error`. Everything a cell can
;; raise becomes one where it is caught (`with-handler`, or the cell itself): a Steel error as
;; it is, a Chez condition through `%as-steel-error`, which maps Chez's who/message templates to
;; Steel's kinds and, for the builtins the kernel reference documents, to Steel's own text.
;;
;; For later prelude files: `(%steel-raise kind message)` raises a Steel error (kind one of
;; the symbols in `%steel-error-kinds`), and `%condition-rules` is the mapping table, keyed on
;; Chez's who and message template; a file adds rules with `%condition-rule!`.

(define-record-type (%steel-error %make-steel-error %steel-error?)
  (fields kind message))

(define %steel-error-kinds
  '(ArityMismatch FreeIdentifier TypeMismatch UnexpectedToken ContractViolation BadSyntax
    ConversionError Io Parse Infallible Generic))

(define (%steel-raise kind message)
  (raise (%make-steel-error kind message)))

(define (%error->string error)
  (string-append "Error: " (symbol->string (%steel-error-kind error)) ": "
                 (%steel-error-message error)))

(%printer-extend! %steel-error? (lambda (error mode recur) (%error->string error)))

(define (%raise-free-identifier name)
  (%steel-raise 'FreeIdentifier
                (string-append "Cannot reference an identifier before its definition: "
                               (symbol->string name))))

;; Steel's `error`: every argument written, without its quotes, each after a space (so the
;; message starts with one: `(error "why" 42)` is ` why 42`).
(define (error . arguments)
  (if (null? arguments)
      (%steel-raise 'ArityMismatch "error takes at least one argument")
      (%steel-raise 'Generic
                    (apply string-append
                           (map (lambda (argument)
                                  (string-append " " (%trim-quotes (%print argument 'write))))
                                arguments)))))

(define (error-object? value) (%steel-error? value))

(define (error-object-message value)
  (if (%steel-error? value)
      (%steel-error-message value)
      (%steel-raise 'TypeMismatch "error-object-message: expected an error object")))

(define (raise-error value)
  (if (%steel-error? value)
      (raise value)
      (%steel-raise 'ConversionError
                    (string-append "Type Mismatch: Type of SteelVal: " (%print value 'write)
                                   " did not match the given type, expecting opaque struct: "
                                   "steel::rerrs::SteelErr"))))

;; The kernel's own raises (src/kernel/scheme/host_api.rs, native.rs, mcp.rs): the message as
;; it is, a Generic error.
(define (%kernel-raise who)
  (lambda arguments
    (if (and (pair? arguments) (null? (cdr arguments)) (string? (car arguments)))
        (%steel-raise 'Generic (car arguments))
        (%steel-raise 'ArityMismatch (string-append who " takes one string")))))

(define %raise (%kernel-raise "%raise"))
(define %native-raise (%kernel-raise "%native-raise"))
(define %mcp-raise (%kernel-raise "%mcp-raise"))

;; `(with-handler handler expr ...)`: the value of the exprs, or, when they raise, the
;; handler's value for the error (evaluated then, as Steel's macro does).
(define-syntax with-handler
  (syntax-rules ()
    [(_ handler expr ...)
     (guard (condition [#t (handler (%as-steel-error condition))])
       expr ...)]))

;; Mapping Chez's conditions. A rule is `(who template . build)`: for a condition whose who
;; (#f for none) and message template are those, `(build irritants)` returns the Steel error,
;; or #f to leave it to the fallback. The fallback keeps Chez's own text, `who: message`, as a
;; TypeMismatch when Chez says a value `is not a` thing, an ArityMismatch for a wrong argument
;; count, and Generic otherwise.
(define %condition-rules '())

(define (%condition-rule! who template build)
  (set! %condition-rules (cons (cons* who template build) %condition-rules)))

(define (%as-steel-error c)
  (cond
    [(%steel-error? c) c]
    [(not (condition? c)) (%make-steel-error 'Generic (%print c 'write))]
    [else
     (let* ([who (and (who-condition? c) (condition-who c))]
            [who (cond [(symbol? who) (symbol->string who)] [(string? who) who] [else #f])]
            [template (if (message-condition? c) (condition-message c) "")]
            [irritants (if (irritants-condition? c) (condition-irritants c) '())]
            [rule (find (lambda (rule)
                          (and (equal? (car rule) who) (equal? (cadr rule) template)))
                        %condition-rules)])
       (or (and rule ((cddr rule) irritants))
           (%make-steel-error (%fallback-kind template) (%chez-text who template irritants))))]))

(define (%fallback-kind template)
  (cond
    [(%string-contains? template "is not a") 'TypeMismatch]
    [(or (%string-contains? template "incorrect argument count")
         (%string-contains? template "incorrect number of arguments"))
     'ArityMismatch]
    [else 'Generic]))

(define (%chez-text who template irritants)
  (let ([text (guard (c [#t template]) (apply format template irritants))])
    (if who (string-append who ": " text) text)))

(define (%string-contains? text part)
  (let ([n (string-length text)] [m (string-length part)])
    (let loop ([i 0])
      (cond
        [(> (+ i m) n) #f]
        [(string=? (substring text i (+ i m)) part) #t]
        [else (loop (+ i 1))]))))

(define (%written value) (%print value 'write))

(define (%type-mismatch text) (%make-steel-error 'TypeMismatch text))
(define (%generic text) (%make-steel-error 'Generic text))

;; Rules for templates any who raises.
;; An unbound name the free-identifier check let through is one a session's `define` declared
;; but whose value never arrived (it raised): Steel's compiler knows the global, and its VM
;; finds no value in the slot at run time.
(%condition-rule! #f "variable ~:s is not bound"
  (lambda (irritants)
    ;; The sandbox's top-level variable is named by a gensym that prints as the name.
    (let ([name (symbol->string (car irritants))])
      (if (hashtable-contains? %session-defined (string->symbol name))
          (%make-steel-error 'Generic (string-append "free identifier: " name))
          (%make-steel-error 'FreeIdentifier
                             (string-append "Cannot reference an identifier before its definition: "
                                            name))))))

(%condition-rule! #f "attempt to apply non-procedure ~s"
  (lambda (irritants)
    (%make-steel-error
      'BadSyntax
      (string-append "Function application not a procedure or function type not supported: "
                     (%written (car irritants))))))

;; A call with the wrong number of arguments. Chez names the call's text; Steel names the
;; builtin (`car expected 1 arguments, got 2`) or calls a closure `function`.
(%condition-rule! #f "incorrect argument count in call ~a"
  (lambda (irritants)
    (let ([call (guard (c [#t #f]) (read (open-input-string (car irritants))))])
      (and (pair? call) (list? call)
           (let* ([head (car call)]
                  [given (length (cdr call))]
                  [procedure (cond
                               [(symbol? head) (guard (c [#t #f]) (%chez-eval head))]
                               [(and (pair? head) (eq? (car head) 'lambda)) 'lambda]
                               [else #f])])
             (%arity-error procedure given (and (pair? head) (eq? (car head) 'lambda) head)))))))

(%condition-rule! #f "incorrect number of arguments ~s to ~s"
  (lambda (irritants)
    (and (= (length irritants) 2) (procedure? (cadr irritants))
         (%arity-error (cadr irritants) (car irritants) #f))))

;; Steel's arity error for calling `procedure` (or the lambda form `form`) with `given`
;; arguments; #f when the expected count is unknown.
(define (%arity-error procedure given form)
  (let ([expected
         (cond
           [form (let loop ([params (cadr form)] [n 0])
                   (cond
                     [(pair? params) (loop (cdr params) (+ n 1))]
                     [(null? params) (cons n #f)]
                     [else (cons n #t)]))]
           [(procedure? procedure)
            (let ([mask (procedure-arity-mask procedure)])
              (cons (%lowest-bit mask) (negative? mask)))]
           [else #f])])
    (and expected
         (let ([n (number->string (car expected))]
               [found (number->string given)]
               [name (and (procedure? procedure) (hashtable-ref %procedure-names procedure #f))])
           (%make-steel-error
             'ArityMismatch
             (cond
               [(and name (> (string-length name) 12)
                     (string=? (substring name 0 11) "#<function:"))
                (string-append (substring name 11 (- (string-length name) 1))
                               " expected " n " arguments, got " found)]
               [(cdr expected)
                (string-append "function expected at least " n " arguments, found " found)]
               [(and form (> given (car expected)))
                (string-append "Anonymous function expected " n " arguments, found " found)]
               [else (string-append "function expected " n " arguments, found " found)]))))))

(define (%lowest-bit mask)
  (if (zero? mask)
      0
      (let loop ([i 0])
        (if (zero? (bitwise-and mask (bitwise-arithmetic-shift-left 1 i)))
            (loop (+ i 1))
            i))))

;; Rules for the builtins the kernel reference documents, in Steel's words.
(define (%rules! whos template build)
  (for-each (lambda (who) (%condition-rule! who template (build who))) whos))

(%rules! '("car" "cdr") "~s is not a pair"
  (lambda (who)
    (lambda (irritants)
      (let ([value (car irritants)])
        (cond
          [(and (null? value) (string=? who "car"))
           (%generic "car resulted in an error - empty list")]
          [(null? value) (%generic "cdr expects a non empty list")]
          [(string=? who "car")
           (%type-mismatch (string-append "car expected a list or pair, found: " (%written value)))]
          [else (%type-mismatch (string-append "cdr expects a list, found: " (%written value)))])))))

(%rules! '("caar" "cadr" "cdar" "cddr" "caddr" "cdddr" "cadddr") "incorrect list structure ~s"
  (lambda (who) (lambda (irritants) (%generic "car resulted in an error - empty list"))))

(%rules! '("+" "-" "*" "/") "~s is not a number"
  (lambda (who)
    (lambda (irritants)
      (%type-mismatch (string-append who " expects a number, found: " (%written (car irritants)))))))

(%rules! '("<" ">" "<=" ">=") "~s is not a real number"
  (lambda (who)
    (lambda (irritants)
      (%type-mismatch (string-append "expected real numbers, found: " (%written (car irritants)))))))

(for-each
  (lambda (entry)
    (%condition-rule! (car entry) "undefined for ~s"
      (lambda (irritants) (%generic (string-append (cdr entry) ": division by zero")))))
  '(("/" . "/") ("quotient" . "truncate-quotient") ("remainder" . "truncate-remainder")
    ("modulo" . "floor-remainder")))

(%rules! '("vector-ref" "vector-set!") "~s is not a valid index for ~s"
  (lambda (who)
    (lambda (irritants)
      (let ([index (car irritants)] [vector (cadr irritants)])
        (if (and (integer? index) (exact? index))
            (%generic (string-append "index out of bounds, index given: " (%written index)
                                     ", length of vector: "
                                     (number->string (vector-length vector))))
            (%type-mismatch (string-append who " expects an integer index, found: "
                                           (%written index))))))))

(%condition-rule! "list-ref" "index ~s is out of range for list ~s"
  (lambda (irritants)
    (let ([list (cadr irritants)])
      (and (list? list)
           (%generic (string-append "out of bounds index in list-ref - list length: "
                                    (number->string (length list))
                                    ", index: " (%written (car irritants))))))))

(%condition-rule! "list-ref" "index ~s is not an exact nonnegative integer"
  (lambda (irritants)
    (%generic (string-append "list-ref expects a positive integer, found: "
                             (%written (car irritants))))))

(%condition-rule! "list-ref" "index ~s reaches a non-pair in ~s"
  (lambda (irritants)
    (%type-mismatch (string-append "list-ref: Cannot convert steel value: "
                                   (%written (cadr irritants)) " to steel list"))))

(%condition-rule! "string-ref" "~s is not a valid index for ~s"
  (lambda (irritants)
    (let ([index (car irritants)] [text (cadr irritants)])
      (and (string? text)
           (%generic (string-append "string-ref: index out of bounds: index: " (%written index)
                                    ", string length: "
                                    (number->string (string-length text))))))))

(%condition-rule! "substring" "~s and ~s are not valid start/end indices for ~s"
  (lambda (irritants)
    (let ([start (car irritants)] [end (cadr irritants)] [text (caddr irritants)])
      (and (string? text) (real? start) (real? end)
           (if (> start end)
               (%generic (string-append
                           "substring: left bound must be less than or equal to the right "
                           "bound: left: " (%written start) ", right: " (%written end)))
               (%generic (string-append "substring: index out of bounds: right bound: "
                                        (%written end))))))))

(define (%cannot-convert prefix value target)
  (%type-mismatch (string-append prefix "Cannot convert steel value: " (%written value)
                                 " to steel " target)))

(%rules! '("string-append" "string=?" "string<?" "string>?" "string<=?" "string>=?")
  "~s is not a string"
  (lambda (who) (lambda (irritants) (%cannot-convert "" (car irritants) "string"))))

(%rules! '("string-length" "string-upcase" "string-downcase" "string->number" "string->list")
  "~s is not a string"
  (lambda (who)
    (lambda (irritants) (%cannot-convert (string-append who ": ") (car irritants) "string"))))

(%condition-rule! "string->symbol" "~s is not a string"
  (lambda (irritants)
    (%type-mismatch (string-append "steel->string: expected string, found "
                                   (%written (car irritants))))))

(%condition-rule! "symbol->string" "~s is not a symbol"
  (lambda (irritants)
    (%type-mismatch (string-append "symbol->string expected a symbol, found "
                                   (%written (car irritants))))))

(%condition-rule! "unbox" "~s is not a box"
  (lambda (irritants) (%cannot-convert "unbox: " (car irritants) "box")))

(%condition-rule! "set-box!" "~s is not a mutable box"
  (lambda (irritants) (%cannot-convert "set-box!: " (car irritants) "box")))

(%condition-rule! "length" "~s is not a proper list"
  (lambda (irritants) (%cannot-convert "length: " (car irritants) "list")))

(%rules! '("reverse" "append" "apply") "~s is not a proper list"
  (lambda (who)
    (lambda (irritants)
      (%type-mismatch (string-append who " expects a list, found: " (%written (car irritants)))))))

(%rules! '("map" "filter" "fold-left" "fold-right" "assoc" "member") "~s is not a proper list"
  (lambda (who)
    (lambda (irritants)
      (%type-mismatch (string-append "car expected a list or pair, found: "
                                     (%written (car irritants)))))))

(%condition-rule! "for-each" "~s is not a proper list"
  (lambda (irritants)
    (%generic (string-append " for-each expected a list, found:  " (%written (car irritants))))))

(for-each
  (lambda (entry)
    (%condition-rule! (car entry) "~s is not a number"
      (lambda (irritants)
        (%type-mismatch (string-append (cdr entry) " expects a number type, found: "
                                       (%written (car irritants)))))))
  '(("inexact" . "exact->inexact") ("exact->inexact" . "exact->inexact")
    ("number->string" . "number->string")))

(%condition-rule! "sqrt" "~s is not a number"
  (lambda (irritants) (%type-mismatch "sqrt expected a number")))

(%condition-rule! "abs" "~s is not a real number"
  (lambda (irritants)
    (%type-mismatch (string-append "abs expects a real number, found: "
                                   (%written (car irritants))))))

(%rules! '("even?" "odd?") "~s is not an integer"
  (lambda (who)
    (lambda (irritants)
      (%type-mismatch (string-append who " requires an integer, found: "
                                     (%written (car irritants)))))))

(%rules! '("char->integer" "char-upcase" "char-downcase") "~s is not a character"
  (lambda (who)
    (lambda (irritants) (%type-mismatch (string-append who ": Expected character")))))

(%condition-rule! "list->string" "~s is not a character"
  (lambda (irritants) (%type-mismatch "list->string expected a list of characters")))

(%condition-rule! "string" "~s is not a character"
  (lambda (irritants)
    (%make-steel-error 'ConversionError
                       (string-append "Cannot convert steel value: " (%written (car irritants))
                                      " to steel character"))))

(%condition-rule! "make-vector" "~s is not a valid vector length"
  (lambda (irritants)
    (%generic "the count is negative: a builtin that builds by a count takes zero or more")))

(%rules! '("map" "apply" "filter" "fold-left" "fold-right" "andmap" "ormap" "sort")
  "~s is not a procedure"
  (lambda (who)
    (lambda (irritants)
      (%make-steel-error
        'BadSyntax
        (string-append "Function application not a procedure or function type not supported: "
                       (%written (car irritants)))))))

(%condition-rule! "for-each" "~s is not a procedure"
  (lambda (irritants)
    (%generic (string-append " for-each expected a function, found:  "
                             (%written (car irritants))))))

(%rules! '("assoc" "assq" "assv") "improperly formed alist ~s"
  (lambda (who)
    (lambda (irritants)
      (%type-mismatch (string-append "car expected a list or pair, found: "
                                     (%written (car irritants)))))))
