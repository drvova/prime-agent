;; define.ss: Steel's definitions and core values beyond Chez's.
;;
;; The front end lowers what has to be seen whole (src/kernel/scheme/chez/translate.rs):
;; `define` and `lambda` with keyword and optional arguments into a rest list read by the
;; `%plist-*` procedures below, exactly as Steel's expander does
;; (vendor/steel-core/src/parser/expand_visitor.rs), and `set!` into `%set!`. The rest are
;; Steel forms and values defined here: `void`, `values`, `define-values`, `struct`.

;; Steel's void is a value; `(void)` applies a non-procedure.
(define void %void)
(define (void? value) (%void? value))

;; Steel's `set!` returns the variable's previous value. Like every name the front end writes
;; into a cell's code (translate.rs `HELPERS`), it is bound under a gensym (`#{pretty unique}`):
;; the cells' environment has it (prelude/core.ss `%cell-name?`), and no Steel source can spell
;; it, so a cell can neither call nor rebind it.
(define-syntax #{%set! pa-kernel-%set!}
  (syntax-rules ()
    [(_ name expr) (let ([previous name]) (set! name expr) previous)]))

;; Steel's `values` is `list`, and `call-with-values` applies the consumer to the list (or to
;; the one value a producer returned).
(define values list)

(define (call-with-values producer consumer)
  (let ([produced (producer)])
    (apply consumer (if (list? produced) produced (list produced)))))

;; `(define-values (name ...) expr)`: each name the item of `expr`'s list at its place.
(define %define-values-list '())

(define-syntax define-values
  (lambda (form)
    (syntax-case form ()
      [(_ (name ...) expr)
       (with-syntax ([(index ...) (iota (length (syntax->datum #'(name ...))))])
         #'(begin
             (set! %define-values-list expr)
             (define name (list-ref %define-values-list index)) ...))])))

;; The lowered keyword and optional arguments (vendor/steel-core/src/primitives/lists.rs). A
;; function's rest list holds its arguments after its plain ones; a keyword (a symbol whose
;; name starts with `#:`) takes the value after it.
(define (%keyword? value)
  (and (symbol? value)
       (let ([name (symbol->string value)])
         (and (> (string-length name) 1)
              (char=? (string-ref name 0) #\#)
              (char=? (string-ref name 1) #\:)))))

;; Whether the rest list fits the declared counts.
(define (%plist-validate-args rest required-keywords required-positional optional-keywords
                              optional-positional rest?)
  (let loop ([rest rest] [keywords 0] [positional 0])
    (cond
      [(null? rest)
       (and (>= positional required-positional)
            (or rest? (<= positional (+ required-positional optional-positional)))
            (>= keywords required-keywords)
            (or rest? (<= keywords (+ required-keywords optional-keywords))))]
      [(%keyword? (car rest))
       (and (pair? (cdr rest)) (loop (cddr rest) (+ keywords 1) positional))]
      [else (loop (cdr rest) keywords (+ positional 1))])))

;; The positional argument at `index`, skipping keyword pairs.
(define (%plist-get-positional-arg rest index)
  (let loop ([rest rest] [at 0])
    (cond
      [(null? rest) (%steel-raise 'Generic "Missing positional arg")]
      [(%keyword? (car rest)) (loop (if (pair? (cdr rest)) (cddr rest) '()) at)]
      [(= at index) (car rest)]
      [else (loop (cdr rest) (+ at 1))])))

;; The rest of the arguments from the positional one at `index`.
(define (%plist-get-positional-arg-list rest index)
  (let loop ([rest rest] [at 0])
    (cond
      [(null? rest) '()]
      [(%keyword? (car rest)) (loop (if (pair? (cdr rest)) (cddr rest) '()) at)]
      [(= at index) rest]
      [else (loop (cdr rest) (+ at 1))])))

;; The optional positional argument at `index`, or `default`. Every symbol is passed over (a
;; keyword with its value), so a symbol is never an optional argument.
(define (%plist-try-get-positional-arg rest index default)
  (let loop ([rest rest] [at 0])
    (cond
      [(null? rest) default]
      [(symbol? (car rest))
       (loop (if (and (%keyword? (car rest)) (pair? (cdr rest))) (cddr rest) (cdr rest)) at)]
      [(= at index) (car rest)]
      [else (loop (cdr rest) (+ at 1))])))

;; A required keyword's value.
(define (%plist-get-kwarg rest keyword function)
  (let ([found (memq keyword rest)])
    (cond
      [(not found)
       (%steel-raise 'Generic (string-append (%print function 'write) " : Key not found: "
                                             (%print keyword 'write)))]
      [(null? (cdr found))
       (%steel-raise 'Generic (string-append (%print function 'write) " : Missing value for key: "
                                             (%print keyword 'write)))]
      [else (cadr found)])))

;; An optional keyword's value, or `default`.
(define (%plist-try-get rest keyword default)
  (let ([found (memq keyword rest)])
    (if (and found (pair? (cdr found))) (cadr found) default)))

(define (%optional-arity-error function)
  (%steel-raise 'Generic (string-append " Optional args - arity mismatch: " function)))

;; Steel's structs (vendor/steel-core/src/scheme/kernel.scm `struct-impl`).
;; `(struct name (field ...) option ...)` defines the constructor `name`, the predicate
;; `name?`, an accessor `name-field` per field and, with `#:mutable`, a setter
;; `set-name-field!` per field. An instance prints as `(name)`, or with `#:transparent` as
;; `(name field-value ...)`; a mutable struct keeps each field in a box, which shows.
(define-record-type (%struct-type %make-struct-type %struct-type?)
  (fields name fields mutable? transparent?))

(define-record-type (%struct %make-struct %struct?)
  (fields type values))

;; Inside a hash (the 'debug mode) a struct still shows its fields as written: `(Some x)`.
(define (%struct-printer instance mode recur)
  (let ([type (%struct-type instance)] [mode (if (eq? mode 'debug) 'write mode)])
    (if (%struct-type-transparent? type)
        (apply string-append
               "(" (symbol->string (%struct-type-name type))
               (append (map (lambda (value) (string-append " " (recur value mode)))
                            (vector->list (%struct-values instance)))
                       (list ")")))
        (string-append "(" (symbol->string (%struct-type-name type)) ")"))))

(%printer-extend! %struct? %struct-printer)

(define (%define-struct name fields mutable? transparent?)
  (let* ([type (%make-struct-type name fields mutable? transparent?)]
         [count (length fields)]
         [label (symbol->string name)]
         [function (string-append "#<function:" label ">")]
         [constructor
          (lambda arguments
            (if (= (length arguments) count)
                (%make-struct type (list->vector (if mutable? (map box arguments) arguments)))
                (%steel-raise 'ArityMismatch
                              (string-append label " expected " (number->string count)
                                             " arguments, found "
                                             (number->string (length arguments))))))]
         [predicate (lambda (value) (and (%struct? value) (eq? (%struct-type value) type)))]
         [field-of (lambda (instance index)
                     (if (predicate instance)
                         (vector-ref (%struct-values instance) index)
                         (%steel-raise 'TypeMismatch
                                       (string-append label " expected a struct and an int, found: "
                                                      (%print instance 'write) " and "
                                                      (number->string index)))))]
         [accessors (let loop ([index 0])
                      (if (= index count)
                          '()
                          (cons (let ([index index])
                                  (if mutable?
                                      (lambda (instance) (unbox (field-of instance index)))
                                      (lambda (instance) (field-of instance index))))
                                (loop (+ index 1)))))]
         [setters (let loop ([index 0])
                    (if (or (not mutable?) (= index count))
                        '()
                        (cons (let ([index index])
                                (lambda (instance value)
                                  (set-box! (field-of instance index) value)))
                              (loop (+ index 1)))))])
    (unless mutable?
      (%procedure-name! constructor function)
      (for-each (lambda (accessor) (%procedure-name! accessor function)) accessors))
    (%procedure-name! predicate function)
    (list constructor predicate accessors setters)))

(define %struct-definition '())

(define-syntax struct
  (lambda (form)
    (define (symbol-append . parts)
      (string->symbol (apply string-append (map (lambda (part)
                                                  (if (symbol? part) (symbol->string part) part))
                                                parts))))
    ;; An option as the front end writes it: a keyword is `(quote |#:name|)`.
    (define (option? datum name)
      (and (pair? datum) (eq? (car datum) 'quote) (pair? (cdr datum))
           (eq? (cadr datum) name)))
    (syntax-case form ()
      [(_ name (field ...) option ...)
       (let* ([struct-name (syntax->datum #'name)]
              [fields (syntax->datum #'(field ...))]
              [options (syntax->datum #'(option ...))]
              [mutable? (exists (lambda (o) (option? o '|#:mutable|)) options)]
              [transparent? (exists (lambda (o) (option? o '|#:transparent|)) options)]
              [named (lambda (symbol) (datum->syntax #'name symbol))])
         (with-syntax ([predicate (named (symbol-append struct-name "?"))]
                       [(accessor ...)
                        (map (lambda (field) (named (symbol-append struct-name "-" field)))
                             fields)]
                       [(setter ...)
                        (if mutable?
                            (map (lambda (field)
                                   (named (symbol-append "set-" struct-name "-" field "!")))
                                 fields)
                            '())]
                       [mutable? mutable?]
                       [transparent? transparent?])
           #'(begin
               (set! %struct-definition
                 (%define-struct 'name '(field ...) mutable? transparent?))
               (define name (car %struct-definition))
               (define predicate (cadr %struct-definition))
               (define-values (accessor ...) (caddr %struct-definition))
               (define-values (setter ...) (cadddr %struct-definition))
               %void)))])))

;; A `define` inside a `begin` that stands where an expression does (translate.rs writes it
;; `(#{%global-define pa-kernel-%global-define} (define name value))`): Steel defines the
;; global, as at the top level, and the form's value is void.
(define (%define-global! name value)
  (hashtable-set! %session-defined name #t)
  (%chez-eval (list 'define name (list 'quote value)))
  %void)

(define-syntax #{%global-define pa-kernel-%global-define}
  (syntax-rules (define)
    [(_ (define name value)) (%define-global! 'name value)]))

;; The lowered keyword and optional arguments' procedures, under the gensyms the front end
;; writes into a cell's code.
(define #{%plist-validate-args pa-kernel-%plist-validate-args} %plist-validate-args)
(define #{%plist-get-positional-arg pa-kernel-%plist-get-positional-arg}
  %plist-get-positional-arg)
(define #{%plist-get-positional-arg-list pa-kernel-%plist-get-positional-arg-list}
  %plist-get-positional-arg-list)
(define #{%plist-try-get-positional-arg pa-kernel-%plist-try-get-positional-arg}
  %plist-try-get-positional-arg)
(define #{%plist-get-kwarg pa-kernel-%plist-get-kwarg} %plist-get-kwarg)
(define #{%plist-try-get pa-kernel-%plist-try-get} %plist-try-get)
(define #{%optional-arity-error pa-kernel-%optional-arity-error} %optional-arity-error)
