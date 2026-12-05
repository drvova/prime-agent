;; scope.ss: the kernel's front end, on the datums Chez's reader read (read.ss): what a cell's
;; forms are as Chez runs them, what they reference for the free-identifier check, and, for a
;; kernel or skill source, the call contract each function it defines declares.
;;
;; Keywords. A symbol that ends in one colon with something before it (`start:`) is the
;; keyword `start:` wherever it is code; quoted, it is the symbol it spells. The kernel holds a
;; keyword as the symbol whose name is `#:start` (the value Steel passed for one at run time,
;; which the call contracts and the `%plist-*` procedures read, and the printer writes
;; `start:`): in code it is written quoted, since it evaluates to itself. The old spelling
;; `#:start` (read.ss `%keyword-mark`) is the same keyword anywhere, quoted or not, for one
;; release: a cell that spells one starts with a call of `%semantics-notice` (subject
;; `keyword`), which tells the kernel's first such cell how it is written now. A keyword is
;; never a variable: `(define x: 1)` is refused as any other non-identifier is.
;;
;; Forms lowered before they run (`%lower`), each to a helper bound under a gensym no cell
;; spells (define.ss; read.ss refuses the `#{...}` that would):
;;
;; - a `define` or `lambda` with keyword or optional parameters becomes
;;   `(%lambda/kw "name" (parameter ...) body ...)`, which define.ss lowers as Steel's expander
;;   did, named after the `define` current once its body is lowered (`anonymous function`
;;   otherwise). Its parameter list's shape is checked first (`%check-parameters`), with
;;   Steel's refusals. In a cell such parameters are deprecated: the cell starts with a
;;   `parameters` notice, which tells the kernel's first such cell to use `case-lambda`;
;; - in a kernel source or a skill's, `(define/kw (name parameter ...) body ...)` is define.ss's
;;   `define/kw` macro; in a cell it is no name of the cell's.
;;
;; A vector or bytevector literal is quoted in code (its items are data). A top-level
;; `(require "module")` is refused as Steel's compiler refused a module it could not find, and
;; a `...` outside a macro template as Steel's compiler refused it, both before anything runs.
;;
;; The free-identifier check (core.ss `%first-free`) reads, from the forms as written, every
;; name in code position that no form around it binds, with the heads of the lists around it,
;; the names the source defines at top level and the macros it defines (`%cell-names`). The
;; binding forms read are `define` (and `define/kw` in a kernel or skill source),
;; `define-values`, `struct`, `lambda`, `case-lambda`, the `let`s, `do`, and bodies' internal
;; definitions. A form a macro heads binds what the macro says, which is not read here: the
;; check passes over a reference inside a form a cell's macro heads.
;;
;; The call contracts (src/kernel/scheme/contracts.rs) of a kernel or skill source are read
;; here too, from the same datums (`%source-contracts`): each public function its top-level
;; `(define/kw (name parameter ...) ...)`, `(define (name parameter ...) ...)` or
;; `(define name (lambda (parameter ...) ...))` defines, the last definition of a name winning,
;; with its keywords, its required and optional counts, whether it takes a rest list, and the
;; call form its refusals show.

;; (%cell-front-end datums mark kernel?): the forms to run (with the notices a cell's
;; deprecated spellings take first), the references, the names defined and the macros defined
;; at top level, and (for a kernel or skill source, `kernel?`) the contracts, as five values.
;; `mark` is the first `#:name` spelling read (read.ss), or #f.
(define %cell-front-end #f)

(let ([car car] [cdr cdr] [cadr cadr] [cddr cddr] [cons cons] [list list] [pair? pair?]
      [null? null?] [symbol? symbol?] [string? string?] [vector? vector?]
      [bytevector? bytevector?] [eq? eq?] [memq memq] [equal? equal?] [member member]
      [symbol->string symbol->string] [string->symbol string->symbol]
      [string-length string-length] [string-ref string-ref] [substring substring]
      [string-append string-append] [char=? char=?] [reverse reverse] [append append]
      [length length] [vector-length vector-length] [vector-ref vector-ref]
      [make-vector make-vector] [vector-set! vector-set!] [number->string number->string]
      [make-eq-hashtable make-eq-hashtable] [hashtable-ref hashtable-ref]
      [hashtable-set! hashtable-set!] [hashtable-contains? hashtable-contains?]
      [format format] [fx+ fx+] [fx- fx-] [fx< fx<] [fx= fx=] [fx> fx>] [fx>= fx>=]
      [exists exists])

  (define lambda/kw '#{%lambda/kw pa-kernel-%lambda/kw})
  (define define/kw* '#{define/kw pa-kernel-define/kw})
  (define notice '#{%semantics-notice pa-kernel-%semantics-notice})

  ;; The heads whose forms hold macro templates: nothing in them is lowered, and `...` is theirs.
  (define template-heads
    '(define-syntax let-syntax letrec-syntax syntax-rules syntax-case define-macro))

  ;; The keyword `datum` spells where it is code, as its name without the colon: `name:`, or a
  ;; `#:name` mark. Or #f.
  (define (code-keyword datum)
    (cond
      [(%keyword-mark? datum) (%keyword-mark-name datum)]
      [(symbol? datum)
       (let* ([name (symbol->string datum)] [n (string-length name)])
         (and (fx> n 1)
              (char=? (string-ref name (fx- n 1)) #\:)
              (not (char=? (string-ref name (fx- n 2)) #\:))
              (substring name 0 (fx- n 1))))]
      [else #f]))

  ;; The symbol the kernel holds keyword `name` as.
  (define (keyword-symbol name) (string->symbol (string-append "#:" name)))

  ;; How a keyword is written: `name:`.
  (define (spelled name) (string-append name ":"))

  ;; The identifier a datum is where it is code: a symbol that is not a keyword.
  (define (name-of datum)
    (and (symbol? datum) (not (code-keyword datum)) datum))

  ;; A list's items up to its tail, and the tail when it is not the empty list (or #f).
  (define (items-of datum)
    (let loop ([datum datum] [items '()])
      (if (pair? datum) (loop (cdr datum) (cons (car datum) items)) (reverse items))))

  (define (tail-of datum)
    (let loop ([datum datum])
      (cond [(pair? datum) (loop (cdr datum))] [(null? datum) #f] [else datum])))

  ;; Whether a datum is a list the way the dialect's reader read one: a pair or the empty list.
  (define (list-datum? datum) (or (pair? datum) (null? datum)))

  (define (map-in-order f items)
    (let loop ([items items] [out '()])
      (if (null? items) (reverse out) (loop (cdr items) (cons (f (car items)) out)))))

  (define (invalid-syntax message)
    (%chez-error #f (string-append "invalid syntax: " message)))

  ;; A parameter list's items (a dotted list after them read as more of them) and its rest
  ;; parameter, or #f.
  (define (parameter-list parameters)
    (if (list-datum? parameters)
        (values (items-of parameters) (tail-of parameters))
        (values '() parameters)))

  ;; Refuses a parameter list with keyword or optional parameters that Steel's expander
  ;; refused, with its error: from the first keyword or default on, a keyword is followed by
  ;; its name or `[name default]`, a default is `[name default]`, and no plain parameter
  ;; follows a default.
  (define (check-parameters items)
    (let skip ([items items])
      (if (and (pair? items)
               (not (code-keyword (car items)))
               (not (list-datum? (car items))))
          (skip (cdr items))
          (let loop ([items items] [seen-default #f])
            (when (pair? items)
              (let ([item (car items)])
                (cond
                  [(code-keyword item)
                   => (lambda (keyword)
                        (when (null? (cdr items))
                          (invalid-syntax
                            (string-append "keyword arg missing variable name: "
                                           (spelled keyword))))
                        (let ([value (cadr items)])
                          (when (and (list-datum? value) (not (fx= (length (items-of value)) 2)))
                            (invalid-syntax "Missing default argument for keyword")))
                        (loop (cddr items) seen-default))]
                  [(list-datum? item)
                   (unless (fx= (length (items-of item)) 2)
                     (invalid-syntax "malformed default argument"))
                   (loop (cdr items) #t)]
                  [else
                   (when seen-default
                     (invalid-syntax
                       "positional arg without default found after default argument"))
                   (loop (cdr items) seen-default)])))))))

  ;; How the items after a list's head are read: a long-form quotation changes how its operand
  ;; is read. A mode is `code`, `data`, or a count of quasiquotations (an unquote at 1 returns
  ;; to code).
  (define (rest-mode head mode)
    (cond
      [(and (eq? mode 'code) (memq head '(quote syntax))) 'data]
      [(and (eq? mode 'code) (memq head '(quasiquote quasisyntax))) 1]
      [(and (fixnum? mode) (memq head '(quasiquote quasisyntax))) (fx+ mode 1)]
      [(and (fixnum? mode) (memq head '(unquote unquote-splicing unsyntax unsyntax-splicing)))
       (if (fx= mode 1) 'code (fx- mode 1))]
      [else mode]))

  ;; ------------------------------------------------------------------------------------------
  ;; The call contracts of a kernel or skill source's top-level definitions: each a list
  ;; `(name keywords required optional variadic? usage)`, keywords as the kernel holds them.

  ;; The parameters of the binding a definition makes, as (name parameters rest?), or #f.
  (define (definition form)
    (and (pair? form) (list? form) (fx>= (length form) 2)
         (memq (car form) '(define define/kw))
         (let ([target (cadr form)])
           (cond
             [(pair? target)
              (and (fx>= (length form) 3)
                   ;; A curried definition: the parameters are the outermost list's and the
                   ;; name is the innermost head.
                   (let loop ([name (car target)])
                     (if (and (pair? name) (not (eq? (car name) 'datum->syntax)))
                         (loop (car name))
                         (list name (append (items-of (cdr target))
                                            (let ([tail (tail-of target)])
                                              (if tail (list tail) '())))
                               (and (tail-of target) #t)))))]
             [(or (vector? target) (bytevector? target)) #f]
             [else
              (and (fx= (length form) 3)
                   (let ([function (car (cddr form))])
                     (and (pair? function) (list? function) (fx>= (length function) 3)
                          (eq? (car function) 'lambda)
                          (let ([parameters (cadr function)])
                            (cond
                              [(list-datum? parameters)
                               (list target
                                     (append (items-of parameters)
                                             (let ([tail (tail-of parameters)])
                                               (if tail (list tail) '())))
                                     (and (tail-of parameters) #t))]
                              [(or (vector? parameters) (bytevector? parameters)) #f]
                              [else (list target (list parameters) #t)])))))]))))

  ;; `datum` as the usage shows it.
  (define (written datum) (format "~a" datum))

  (define (contract-of form)
    (let ([found (definition form)])
      (and found
           (name-of (car found))
           (not (char=? (string-ref (symbol->string (car found)) 0) #\%))
           (let ([name (car found)] [rest? (car (cddr found))])
             (let loop ([parameters (cadr found)] [keywords '()] [required 0] [optional 0]
                        [variadic #f] [usage (list (symbol->string name) "(")])
               (cond
                 [(null? parameters)
                  (list name (reverse keywords) required optional variadic
                        (apply string-append (reverse (cons ")" usage))))]
                 [(code-keyword (car parameters))
                  => (lambda (keyword)
                       ;; The keyword's binding and default follow it.
                       (loop (if (pair? (cdr parameters)) (cddr parameters) '())
                             (cons (keyword-symbol keyword) keywords) required optional
                             variadic (cons (string-append " " (spelled keyword)) usage)))]
                 [(and rest? (null? (cdr parameters)))
                  (loop '() keywords required optional #t
                        (cons (string-append " . " (written (car parameters))) usage))]
                 [(list-datum? (car parameters))
                  ;; `[name default]`.
                  (let ([binding (and (pair? (car parameters)) (car (car parameters)))])
                    (loop (cdr parameters) keywords required (fx+ optional 1) variadic
                          (if (eq? binding 'legacy-options)
                              usage
                              (cons (string-append " [" (if binding (written binding) "") "]")
                                    usage))))]
                 [else
                  (loop (cdr parameters) keywords (fx+ required 1) optional variadic
                        (cons (string-append " " (written (car parameters))) usage))]))))))

  (define (source-contracts forms)
    (let loop ([forms forms] [contracts '()])
      (if (null? forms)
          (reverse contracts)
          (let ([contract (contract-of (car forms))])
            (loop (cdr forms)
                  (if contract
                      ;; The last definition of a name wins.
                      (cons contract
                            (let drop ([kept contracts])
                              (cond
                                [(null? kept) '()]
                                [(eq? (car (car kept)) (car contract)) (drop (cdr kept))]
                                [else (cons (car kept) (drop (cdr kept)))])))
                      contracts))))))

  ;; ------------------------------------------------------------------------------------------
  ;; What the forms reference, define and define as macros, for the free-identifier check.

  (define (cell-names forms definer?)
    (define scopes (list (make-eq-hashtable)))
    (define heads '())
    (define references '())
    (define defines '())
    (define macros '())

    (define (bound? name)
      (exists (lambda (scope) (hashtable-contains? scope name)) scopes))

    (define (bind! name)
      (when name (hashtable-set! (car scopes) name #t)))

    (define (reference! name)
      (unless (bound? name)
        (set! references
          (cons (cons name
                      (let dedup ([heads (reverse heads)] [kept '()])
                        (cond
                          [(null? heads) (reverse kept)]
                          [(memq (car heads) kept) (dedup (cdr heads) kept)]
                          [else (dedup (cdr heads) (cons (car heads) kept))])))
                references))))

    (define (scoped walk)
      (set! scopes (cons (make-eq-hashtable) scopes))
      (walk)
      (set! scopes (cdr scopes)))

    ;; Binds the names `form` defines in the current scope (the cell's own at the top level,
    ;; where they are recorded).
    (define (define-names form top?)
      (when (pair? form)
        (let* ([items (items-of form)] [head (name-of (car items))])
          (define (defined! name)
            (when name
              (bind! name)
              (when top? (set! defines (cons name defines)))))
          (cond
            [(memq head '(define/kw define define/contract))
             (when (or definer? (not (eq? head 'define/kw)))
               (when (pair? (cdr items))
                 (let ([target (cadr items)])
                   (defined! (name-of (if (pair? target) (car target) target))))))]
            [(eq? head 'define-values)
             (when (and (pair? (cdr items)) (pair? (cadr items)))
               (for-each (lambda (item) (defined! (name-of item))) (items-of (cadr items))))]
            [(eq? head 'struct) (for-each defined! (struct-names items))]
            [(eq? head 'define-record-type) (for-each defined! (record-names items))]
            [(memq head '(define-syntax define-macro))
             (let ([name (and (pair? (cdr items)) (name-of (cadr items)))])
               (when name
                 (when top? (set! macros (cons name macros)))
                 (bind! name)))]
            [(eq? head 'begin) (for-each (lambda (item) (define-names item top?)) (cdr items))]
            [else #f]))))

    ;; The names `(struct name (field ...) option ...)` defines.
    (define (struct-names items)
      (let ([name (and (pair? (cdr items)) (name-of (cadr items)))])
        (if (not name)
            '()
            (let* ([fields (if (and (pair? (cddr items)) (list-datum? (car (cddr items))))
                               (let loop ([fields (items-of (car (cddr items)))])
                                 (cond
                                   [(null? fields) '()]
                                   [(name-of (car fields)) (cons (car fields) (loop (cdr fields)))]
                                   [else (loop (cdr fields))]))
                               '())]
                   [mutable? (and (pair? (cddr items))
                                  (exists (lambda (option)
                                            (equal? (code-keyword option) "mutable"))
                                          (cdr (cddr items))))]
                   [label (symbol->string name)]
                   [named (lambda parts (string->symbol (apply string-append parts)))])
              (append (list name (named label "?"))
                      (map-in-order (lambda (field) (named label "-" (symbol->string field)))
                                    fields)
                      (if mutable?
                          (map-in-order
                            (lambda (field) (named "set-" label "-" (symbol->string field) "!"))
                            fields)
                          '()))))))

    ;; The names `(define-record-type name-spec clause ...)` defines (R6RS): the record name,
    ;; its constructor and predicate (`make-name` and `name?` unless the name spec gives them),
    ;; and each field's accessor (`name-field`) and, for a mutable field, mutator
    ;; (`name-field-set!`) unless its spec gives them.
    (define (record-names items)
      (let* ([spec (and (pair? (cdr items)) (cadr items))]
             [parts (cond [(name-of spec) (list spec)]
                          [(list-datum? spec) (items-of spec)]
                          [else '()])]
             [name (and (pair? parts) (name-of (car parts)))])
        (if (not name)
            '()
            (let* ([label (symbol->string name)]
                   [named (lambda parts (string->symbol (apply string-append parts)))]
                   [given (lambda (at fallback)
                            (if (fx> (length parts) at) (name-of (list-ref parts at)) fallback))]
                   [fields
                    (fold-left
                      (lambda (acc clause)
                        (if (and (list-datum? clause) (pair? (items-of clause))
                                 (eq? (name-of (car (items-of clause))) 'fields))
                            (append acc (cdr (items-of clause)))
                            acc))
                      '() (cddr items))]
                   [field-names
                    (lambda (field)
                      (let* ([spec (if (list-datum? field) (items-of field) (list 'immutable field))]
                             [kind (and (pair? spec) (name-of (car spec)))]
                             [field (and (pair? spec) (pair? (cdr spec)) (name-of (cadr spec)))]
                             [part (lambda (at) (and (fx> (length spec) at) (name-of (list-ref spec at))))])
                        (if (not field)
                            '()
                            (let ([accessor (or (part 2)
                                                (named label "-" (symbol->string field)))])
                              (if (eq? kind 'mutable)
                                  (list accessor
                                        (or (part 3)
                                            (named label "-" (symbol->string field) "-set!")))
                                  (list accessor))))))])
              (append (list name
                            (given 1 (named "make-" label))
                            (given 2 (named label "?")))
                      (apply append (map-in-order field-names fields)))))))

    ;; `(guard (variable clause ...) body ...)`: the body, then the clauses, as `cond`'s, with
    ;; the variable bound in them.
    (define (guard-form rest)
      (when (and (pair? rest) (list-datum? (car rest)) (pair? (items-of (car rest))))
        (body (cdr rest))
        (scoped
          (lambda ()
            (bind! (name-of (car (items-of (car rest)))))
            (for-each (lambda (clause)
                        (if (pair? clause) (in-order (items-of clause) 'guard) (code clause)))
                      (cdr (items-of (car rest))))))))

    ;; `(record-case expression [key formals body ...] ... [else body ...])`: each clause's
    ;; formals are bound in its body.
    (define (record-case-form rest)
      (when (pair? rest)
        (code (car rest))
        (for-each
          (lambda (clause)
            (when (and (list-datum? clause) (pair? (items-of clause)))
              (let ([parts (items-of clause)])
                (if (eq? (name-of (car parts)) 'else)
                    (body (cdr parts))
                    (when (pair? (cdr parts)) (lambda-form (cadr parts) (cddr parts)))))))
          (cdr rest))))

    (define (code datum)
      (cond
        [(pair? datum) (list-form datum)]
        [(name-of datum) (reference! datum)]
        [else #f]))

    (define (codes items) (for-each code items))

    ;; A quasiquoted datum `depth` quasiquotes deep: only what is unquoted back to depth 0 is
    ;; code.
    (define (quasi datum depth)
      (cond
        [(pair? datum)
         (let ([items (items-of datum)] [head (name-of (car datum))])
           (cond
             [(and (memq head '(unquote unquote-splicing unsyntax unsyntax-splicing))
                   (fx= (length items) 2) (not (tail-of datum)))
              (if (fx= depth 1) (code (cadr items)) (quasi (cadr items) (fx- depth 1)))]
             [(and (memq head '(quasiquote quasisyntax)) (fx= (length items) 2)
                   (not (tail-of datum)))
              (quasi (cadr items) (fx+ depth 1))]
             [else
              (for-each (lambda (item) (quasi item depth)) items)
              (let ([tail (tail-of datum)]) (when tail (quasi tail depth)))]))]
        [(vector? datum)
         (let loop ([i 0])
           (when (fx< i (vector-length datum))
             (quasi (vector-ref datum i) depth)
             (loop (fx+ i 1))))]
        [else #f]))

    ;; A body: its internal definitions bind throughout it.
    (define (body items)
      (for-each (lambda (item) (define-names item #f)) items)
      (codes items))

    (define (list-form datum)
      (let* ([items (items-of datum)] [tail (tail-of datum)] [head (name-of (car items))]
             [rest (cdr items)])
        (if (and head (bound? head))
            (application items tail head)
            (cond
              ;; Data, macro templates and forms whose parts are not code.
              [(memq head '(quote syntax define-syntax define-macro let-syntax letrec-syntax
                            syntax-rules syntax-case require provide struct
                            define-record-type))
               #f]
              [(memq head '(quasiquote quasisyntax)) (when (pair? rest) (quasi (car rest) 1))]
              ;; An unquote outside any quasiquote: its operand is code.
              [(memq head '(unquote unquote-splicing unsyntax unsyntax-splicing))
               (if (and (pair? rest) (null? (cdr rest)) (not tail))
                   (code (car rest))
                   (application items tail head))]
              [(memq head '(define/kw define define/contract))
               ;; In a cell, the definer is the only name the form references: its parameters
               ;; are not a call's arguments.
               (if (and (eq? head 'define/kw) (not definer?))
                   (reference! 'define/kw)
                   (define-form rest))]
              [(eq? head 'define-values)
               (when (and (pair? rest) (pair? (car rest)))
                 (for-each (lambda (item) (bind! (name-of item))) (items-of (car rest))))
               (when (pair? rest) (codes (cdr rest)))]
              [(eq? head 'lambda) (when (pair? rest) (lambda-form (car rest) (cdr rest)))]
              [(eq? head 'case-lambda)
               (for-each
                 (lambda (clause)
                   (when (pair? clause)
                     (lambda-form (car clause) (cdr (items-of clause)))))
                 rest)]
              [(eq? head 'let) (let-form rest 'parallel)]
              [(eq? head 'let*) (let-form rest 'sequential)]
              [(memq head '(letrec letrec*)) (let-form rest 'recursive)]
              [(memq head '(let-values let*-values)) (let-values-form rest)]
              [(eq? head 'do) (do-form rest)]
              [(eq? head 'guard) (guard-form rest)]
              [(eq? head 'record-case) (record-case-form rest)]
              [(eq? head 'case)
               (when (pair? rest)
                 (code (car rest))
                 (for-each (lambda (clause)
                             (when (pair? clause) (codes (cdr (items-of clause)))))
                           (cdr rest)))]
              ;; Forms whose parts are compiled in order, not as a call.
              [(memq head '(if when unless begin and or with-handler)) (in-order rest head)]
              [(eq? head 'cond)
               (for-each (lambda (clause)
                           (if (pair? clause) (in-order (items-of clause) head) (code clause)))
                         rest)]
              [(eq? head 'set!)
               (when (pair? rest)
                 (codes (cdr rest))
                 (let ([name (name-of (car rest))]) (when name (reference! name))))]
              [else (application items tail head)]))))

    ;; A call (or a form not read here): every item is code, and a symbol head is one of the
    ;; heads around the items after it. A call's arguments are read before its function, so a
    ;; free name among them is the one reported.
    (define (application items tail head)
      (when head (set! heads (cons head heads)))
      (codes (cdr items))
      (when tail (code tail))
      (when head (set! heads (cdr heads)))
      (code (car items)))

    (define (in-order items head)
      (when head (set! heads (cons head heads)))
      (codes items)
      (when head (set! heads (cdr heads))))

    (define (define-form rest)
      (when (pair? rest)
        (let ([target (car rest)])
          (cond
            [(not (list-datum? target))
             (bind! (name-of target))
             (codes (cdr rest))]
            [(and (pair? target) (name-of (car target)))
             ;; `(define (name . parameters) body ...)`: every other name in the signature is
             ;; a parameter of the body. A signature without a name at its head
             ;; (`(define ((f a) b) ...)`) is not read: Chez refuses the form when it runs.
             (bind! (car target))
             (let ([parameters (append (cdr (items-of target))
                                       (let ([tail (tail-of target)])
                                         (if tail (list tail) '())))])
               (scoped (lambda ()
                         (codes (parameters! parameters))
                         (body (cdr rest)))))]
            [else #f]))))

    ;; Binds a parameter list's names in the current scope and returns its default
    ;; expressions (`[name default]`).
    (define (parameters! parameters)
      (let loop ([parameters parameters] [defaults '()])
        (if (null? parameters)
            (reverse defaults)
            (let ([parameter (car parameters)])
              (if (list-datum? parameter)
                  (let ([items (items-of parameter)])
                    (when (pair? items) (bind! (name-of (car items))))
                    (loop (cdr parameters)
                          (append (reverse (if (pair? items) (cdr items) '())) defaults)))
                  (begin
                    (bind! (name-of parameter))
                    (loop (cdr parameters) defaults)))))))

    (define (lambda-form parameters forms)
      (scoped (lambda ()
                (codes (parameters!
                         (if (list-datum? parameters)
                             (append (items-of parameters)
                                     (let ([tail (tail-of parameters)])
                                       (if tail (list tail) '())))
                             (list parameters))))
                (body forms))))

    (define (let-form rest kind)
      ;; A named let: `(let loop ((v init) ...) body ...)`.
      (let* ([name (and (pair? rest) (name-of (car rest)))]
             [rest (if name (cdr rest) rest)])
        (when (pair? rest)
          (let ([pairs (if (list-datum? (car rest))
                           (map-in-order
                             (lambda (binding)
                               (if (list-datum? binding)
                                   (let ([parts (items-of binding)])
                                     (cons (and (pair? parts) (name-of (car parts)))
                                           (if (and (pair? parts) (pair? (cdr parts)))
                                               (list (cadr parts))
                                               '())))
                                   (cons (name-of binding) '())))
                             (items-of (car rest)))
                           '())])
            (scoped
              (lambda ()
                (cond
                  [(eq? kind 'parallel)
                   (for-each (lambda (pair) (codes (cdr pair))) pairs)
                   (for-each (lambda (pair) (bind! (car pair))) pairs)]
                  [(eq? kind 'sequential)
                   (for-each (lambda (pair) (codes (cdr pair)) (bind! (car pair))) pairs)]
                  [else
                   (for-each (lambda (pair) (bind! (car pair))) pairs)
                   (for-each (lambda (pair) (codes (cdr pair))) pairs)])
                (bind! name)
                (body (cdr rest))))))))

    (define (let-values-form rest)
      (when (and (pair? rest) (list-datum? (car rest)))
        (scoped
          (lambda ()
            (for-each
              (lambda (binding)
                (when (list-datum? binding)
                  (let ([parts (items-of binding)])
                    (when (pair? parts)
                      (codes (cdr parts))
                      (let ([formals (car parts)])
                        (parameters!
                          (if (list-datum? formals)
                              (append (items-of formals)
                                      (let ([tail (tail-of formals)])
                                        (if tail (list tail) '())))
                              (list formals))))))))
              (items-of (car rest)))
            (body (cdr rest))))))

    (define (do-form rest)
      (let ([specs (if (and (pair? rest) (list-datum? (car rest)))
                       (let loop ([specs (items-of (car rest))])
                         (cond
                           [(null? specs) '()]
                           [(list-datum? (car specs))
                            (cons (items-of (car specs)) (loop (cdr specs)))]
                           [else (loop (cdr specs))]))
                       '())])
        (for-each (lambda (spec)
                    (when (and (pair? spec) (pair? (cdr spec))) (code (cadr spec))))
                  specs)
        (scoped
          (lambda ()
            (for-each (lambda (spec) (when (pair? spec) (bind! (name-of (car spec))))) specs)
            (for-each (lambda (spec)
                        (when (and (pair? spec) (pair? (cdr spec))) (codes (cddr spec))))
                      specs)
            (when (pair? rest) (codes (cdr rest)))))))

    (for-each (lambda (form) (define-names form #t)) forms)
    (codes forms)
    ;; Each reference once, in the order they appear.
    (let ([seen (make-eq-hashtable)])
      (values
        (let loop ([references (reverse references)] [kept '()])
          (cond
            [(null? references) (reverse kept)]
            [(member (cdr (car references)) (hashtable-ref seen (car (car references)) '()))
             (loop (cdr references) kept)]
            [else
             (hashtable-set! seen (car (car references))
                             (cons (cdr (car references))
                                   (hashtable-ref seen (car (car references)) '())))
             (loop (cdr references) (cons (car references) kept))]))
        (reverse defines)
        (reverse macros))))

  (set! %cell-front-end
    (lambda (datums mark kernel?)
      ;; The lowering's state: how many macro templates the datum being lowered is inside, the
      ;; `define` being lowered (set by each `define`, cleared when it ends, not restored, as
      ;; Steel's expander tracked it), and whether a parameter list was lowered.
      (define templates 0)
      (define define-name #f)
      (define lowered #f)

      (define (keyword-in name mode)
        (if (eq? mode 'code) (list 'quote (keyword-symbol name)) (keyword-symbol name)))

      (define (lower datum mode)
        (cond
          [(%keyword-mark? datum) (keyword-in (%keyword-mark-name datum) mode)]
          [(symbol? datum)
           (cond
             [(and (eq? mode 'code) (code-keyword datum)) => (lambda (name) (keyword-in name mode))]
             [(and (eq? datum '...) (eq? mode 'code) (fx= templates 0))
              (%chez-error #f "misplaced aux keyword ...")]
             [else datum])]
          [(pair? datum) (lower-list datum mode)]
          [(vector? datum)
           (let* ([n (vector-length datum)] [out (make-vector n)]
                  [inner (if (eq? mode 'code) 'data mode)])
             (let fill ([i 0])
               (when (fx< i n)
                 (vector-set! out i (lower (vector-ref datum i) inner))
                 (fill (fx+ i 1))))
             (if (eq? mode 'code) (list 'quote out) out))]
          [(bytevector? datum) (if (eq? mode 'code) (list 'quote datum) datum)]
          [else datum]))

      (define (lower-code datum) (lower datum 'code))

      (define (lower-list datum mode)
        (let ([head (name-of (car datum))] [proper? (list? datum)])
          (cond
            [(and (eq? mode 'code) (fx= templates 0) proper? (eq? head 'lambda)
                  (pair? (cdr datum)))
             (lower-lambda (cadr datum) (cddr datum))]
            [(and (eq? mode 'code) (fx= templates 0) proper? (eq? head 'define)
                  (pair? (cdr datum)))
             (lower-define datum)]
            [(and (eq? mode 'code) (fx= templates 0) proper? (eq? head 'define/kw) kernel?)
             (lower-define/kw datum)]
            [else
             (let ([template (and (eq? mode 'code) (memq head template-heads) #t)]
                   [rest (rest-mode head mode)])
               (when template (set! templates (fx+ templates 1)))
               (let ([out (cons (lower (car datum) mode)
                                (let loop ([items (cdr datum)])
                                  (cond
                                    [(pair? items)
                                     (let ([item (lower (car items) rest)])
                                       (cons item (loop (cdr items))))]
                                    [(null? items) '()]
                                    [else (lower items rest)])))])
                 (when template (set! templates (fx- templates 1)))
                 out))])))

      ;; `(lambda parameters body ...)`, handed to `%lambda/kw` when a parameter is a keyword
      ;; or has a default. The name is the `define` current once the body is lowered.
      (define (lower-lambda parameters body)
        (let-values ([(items tail) (parameter-list parameters)])
          (if (not (exists (lambda (item) (or (code-keyword item) (list-datum? item))) items))
              (cons 'lambda (cons (lower parameters 'data) (map-in-order lower-code body)))
              (begin
                (check-parameters items)
                (set! lowered #t)
                (let* ([body (map-in-order lower-code body)]
                       [function (or define-name "anonymous function")])
                  (cons lambda/kw
                        (cons function (cons (lower-parameters items tail) body))))))))

      ;; `(define (name . parameters) body ...)` is `(define name (lambda parameters body ...))`.
      (define (lower-define datum)
        (let ([target (cadr datum)])
          (if (and (pair? target) (name-of (car target)))
              (begin
                (set! define-name (symbol->string (car target)))
                (let ([function (lower-lambda (cdr target) (cddr datum))])
                  (set! define-name #f)
                  (list 'define (car target) function)))
              (begin
                (set! define-name (and (name-of target) (symbol->string target)))
                (let ([items (map-in-order lower-code (cdr datum))])
                  (set! define-name #f)
                  (cons 'define items))))))

      ;; `(define/kw (name parameter ...) body ...)` in a kernel or skill source: the
      ;; `define/kw` macro under its gensym, its parameters as `%lambda/kw` takes them.
      (define (lower-define/kw datum)
        (let ([target (and (pair? (cdr datum)) (cadr datum))])
          (unless (and (pair? target) (name-of (car target)))
            (%chez-error 'define/kw "expected (define/kw (name parameter ...) body ...)"))
          (let-values ([(items tail) (parameter-list (cdr target))])
            (check-parameters items)
            (set! define-name (symbol->string (car target)))
            (let* ([parameters (lower-parameters items tail)]
                   [body (map-in-order lower-code (cddr datum))])
              (set! define-name #f)
              (cons define/kw* (cons (cons (car target) parameters) body))))))

      ;; A parameter list as `%lambda/kw` takes it: a keyword as the symbol the kernel holds,
      ;; `[name default]` as `(name default)` with the default as code, any other parameter as
      ;; data, the rest parameter after a dot.
      (define (lower-parameters items tail)
        (if (and (null? items) tail)
            (lower tail 'data)
            (let loop ([items items])
              (cond
                [(pair? items)
                 (let* ([item (car items)]
                        [out (cond
                               [(code-keyword item) => keyword-symbol]
                               [(and (pair? item) (fx= (length (items-of item)) 2))
                                (list (lower (car item) 'data) (lower (cadr item) 'code))]
                               [else (lower item 'data)])])
                   (cons out (loop (cdr items))))]
                [tail (lower tail 'data)]
                [else '()]))))

      ;; The module a top-level `(require "module")` names.
      (define (required-module form)
        (and (pair? form) (eq? (car form) 'require) (pair? (cdr form)) (null? (cddr form))
             (string? (cadr form))
             (cadr form)))

      (let* ([forms (map-in-order
                      (lambda (form)
                        (let ([module (required-module form)])
                          (when module
                            ;; Steel's compiler resolved a module before the cell ran; none of
                            ;; Steel's modules exists on Chez.
                            (%chez-error #f (format "Unable to find builtin module: ~s" module))))
                        (lower form 'code))
                      datums)]
             [forms (if (and lowered (not kernel?))
                        (cons (list notice ''parameters #f) forms)
                        forms)]
             [forms (if (and mark (not kernel?))
                        (cons (list notice ''keyword mark) forms)
                        forms)])
        (let-values ([(references defines macros) (cell-names datums kernel?)])
          (values forms references defines macros
                  (if kernel? (source-contracts datums) '())))))))
