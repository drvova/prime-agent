;; define.ss: the kernel's definitions beyond Chez's.
;;
;; Keyword and optional parameters of the kernel's own functions (and a skill's) are lowered
;; here, by the macros `%lambda/kw` and `define/kw` below, into a rest list read by the
;; `%plist-*` procedures, exactly as Steel's expander does (steel-core 0.8.3
;; src/parser/expand_visitor.rs). The front end (src/kernel/scheme/chez/prelude/scope.ss) only
;; checks the parameter list's shape and hands it over.

;; The lowered keyword and optional arguments (steel-core 0.8.3 src/primitives/lists.rs). A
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
      [(null? rest) (%chez-error #f "missing positional argument")]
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
       (%raise-generic function "keyword ~s is required" keyword)]
      [(null? (cdr found)) (%raise-generic function "keyword ~s has no value" keyword)]
      [else (cadr found)])))

;; An optional keyword's value, or `default`.
(define (%plist-try-get rest keyword default)
  (let ([found (memq keyword rest)])
    (if (and found (pair? (cdr found))) (cadr found) default)))

(define (%optional-arity-error function)
  (%chez-error #f (string-append "incorrect number of arguments to " function)))

;; ---------------------------------------------------------------------------------------------
;; Keyword and optional parameters.
;;
;;   (%lambda/kw "function" (parameter ...) body ...)
;;
;; is a lambda whose parameters after its plain ones are keywords and defaults: `#:key name`
;; (a required keyword), `#:key [name default]`, `[name default]` (an optional positional
;; one), a plain one after those (a required positional one), and a rest parameter after a
;; dot. The keyword is the symbol `#:key` (the front end reads `key:` in code as it). It is
;; Steel's lowering: the plain parameters before the first keyword or default stay, the rest
;; list is checked against the declared counts (`%plist-validate-args`, failing with
;; `Optional args - arity mismatch: <function>`), and the later parameters are bound by one
;; application, keywords first, each read from the rest list. A required keyword missing
;; names `function`. The rest list is the macro's own identifier, so no body can capture it.
;;
;; The front end writes a kernel source's or a skill's `define` or `lambda` with keyword or
;; optional parameters as this, under its gensym, which the reader refuses to spell. A cell's
;; own `define` and `lambda` take R6RS's parameters only.
(define-syntax #{%lambda/kw pa-kernel-%lambda/kw}
  (lambda (form)
    (define (keyword? parameter)
      (let ([datum (syntax->datum parameter)]) (and (symbol? datum) (%keyword? datum))))
    (define (default? parameter) (pair? (syntax->datum parameter)))
    (define (backwards items)
      (let loop ([items items] [out '()])
        (if (null? items) out (loop (cdr items) (cons (car items) out)))))
    ;; The parameter list's items, and its rest parameter or #f.
    (define (split parameters)
      (syntax-case parameters ()
        [() (cons '() #f)]
        [(parameter . more)
         (let ([split (split #'more)]) (cons (cons #'parameter (car split)) (cdr split)))]
        [rest (cons '() #'rest)]))
    (syntax-case form ()
      [(macro function parameters body ...)
       (let* ([split (split #'parameters)]
              [named (datum->syntax #'macro (string->symbol (syntax->datum #'function)))])
         (let plain ([items (car split)] [formals '()])
           (if (and (pair? items) (not (keyword? (car items))) (not (default? (car items))))
               (plain (cdr items) (cons (car items) formals))
               ;; Each later parameter as (bound . getter): keywords, then positionals.
               (let loop ([items items] [keywords '()] [positionals '()] [required-keywords 0]
                          [optional-keywords 0] [required-positional 0]
                          [optional-positional 0])
                 (cond
                   [(pair? items)
                    (let ([item (car items)])
                      (cond
                        [(and (keyword? item) (pair? (cdr items)))
                         (with-syntax ([key item])
                           (syntax-case (cadr items) ()
                             [(name default)
                              (loop (cddr items)
                                    (cons (cons #'name #'(%plist-try-get %rest 'key default))
                                          keywords)
                                    positionals required-keywords (+ optional-keywords 1)
                                    required-positional optional-positional)]
                             [name
                              (with-syntax ([function named])
                                (loop (cddr items)
                                      (cons (cons #'name
                                                  #'(%plist-get-kwarg %rest 'key 'function))
                                            keywords)
                                      positionals (+ required-keywords 1) optional-keywords
                                      required-positional optional-positional))]))]
                        [(default? item)
                         (with-syntax ([at (+ required-positional optional-positional)])
                           (syntax-case item ()
                             [(name default)
                              (loop (cdr items) keywords
                                    (cons (cons #'name
                                                #'(%plist-try-get-positional-arg %rest at default))
                                          positionals)
                                    required-keywords optional-keywords required-positional
                                    (+ optional-positional 1))]))]
                        [else
                         (with-syntax ([at (+ required-positional optional-positional)])
                           (loop (cdr items) keywords
                                 (cons (cons item #'(%plist-get-positional-arg %rest at))
                                       positionals)
                                 required-keywords optional-keywords (+ required-positional 1)
                                 optional-positional))]))]
                   [else
                    (let ([bound (append (backwards keywords)
                                         (backwards
                                           (if (cdr split)
                                               (with-syntax
                                                 ([at (+ required-positional optional-positional)])
                                                 (cons (cons (cdr split)
                                                             #'(%plist-get-positional-arg-list
                                                                 %rest at))
                                                       positionals))
                                               positionals)))])
                      (with-syntax ([(formal ...) (backwards formals)]
                                    [(name ...) (map car bound)]
                                    [(getter ...) (map cdr bound)]
                                    [required-keywords required-keywords]
                                    [required-positional required-positional]
                                    [optional-keywords optional-keywords]
                                    [optional-positional optional-positional]
                                    [rest? (if (cdr split) #t #f)])
                        #'(lambda (formal ... . %rest)
                            (if (%plist-validate-args %rest required-keywords required-positional
                                                      optional-keywords optional-positional rest?)
                                ((lambda (name ...) body ...) getter ...)
                                (%optional-arity-error function)))))])))))])))

;; `(define/kw (name parameter ...) body ...)`: how the kernel's own sources (and a skill's)
;; define a function with keyword or optional parameters, `name:` in code for each keyword:
;;
;;   (define/kw (fs-read path start: [start (void)] end: [end (void)]) ...)
;;
;; It is `name` bound to the `%lambda/kw` of its parameters, named after it. The call
;; contracts read the same form (src/kernel/scheme/contracts.rs). The front end writes it under
;; its gensym only in a kernel source or a skill's, so no cell spells it.
(define-syntax #{define/kw pa-kernel-define/kw}
  (lambda (form)
    (syntax-case form ()
      [(_ (name . parameters) body ...)
       (with-syntax ([function (symbol->string (syntax->datum #'name))])
         #'(define name (#{%lambda/kw pa-kernel-%lambda/kw} function parameters body ...)))])))

