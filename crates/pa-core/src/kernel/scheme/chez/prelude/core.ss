;; core.ss: the first file of the prelude (the load order is `PRELUDE` in
;; src/kernel/scheme/chez/mod.rs). It holds what every later file builds on: Chez's own
;; procedures the prelude rebinds, kept under reserved names first; the void value; and the cell
;; protocol with its free-identifier check.
;;
;; Reserved names. Every name the prelude defines for its own use starts with `%`. A name R6RS
;; or Chez also defines answers what R6RS and Chez define and fails with Chez's error
;; (errors.ss). The free-identifier check and the left-to-right evaluation order below are the
;; kernel's own rules.
;;
;; Two environments. Everything here, and the kernel after it, is evaluated in the sandbox's own
;; environment, the kernel's. A cell runs in another, the cells' environment (`%open-cells!`
;; below): a copy of the names `names.ss` opens to cells, made once the prelude and the kernel's
;; plumbing (kernel.ss) have loaded; the session's primitives and the kernel's functions are
;; copied in as they are defined (kernel.rs). No reserved `%` name is copied (the prelude's,
;; kernel.ss's, the session's primitives and values, the kernel's sources' helpers: `%publish!`),
;; so a cell can neither name nor rebind one. A binding the cell
;; changes there (`define`, `set!`) is the copy's: the procedures and macros defined here were
;; compiled against the kernel's environment and keep reading its bindings, so nothing a cell
;; defines changes how the prelude, the kernel's functions or their call checks behave. (Chez
;; resolves a macro's free identifiers in the environment it was defined in, also where a copy
;; of it is expanded.) The few helpers the front end writes into a cell's own code
;; (scope.ss) are bound under gensyms instead, which the reader refuses to spell (read.ss).
;;
;; Rule for every prelude file: it is evaluated in the sandbox, so it reaches only whitelisted
;; names (whitelist.txt) and what earlier files defined. Later files rebind some of Chez's names
;; (`display`, `write`, `map`, ...): prelude code calls Chez's versions through
;; the `%chez-` names below, never the rebound ones, because a top-level reference reads the
;; binding current when it runs.

(define %chez-values values)
(define %chez-call-with-values call-with-values)
(define %chez-display display)
(define %chez-write write)
(define %chez-error error)
;; Chez's `eval`: the kernel's (checks.ss) refuses code nested past the kernel's depth first.
(define %chez-eval eval)

;; The void object, `(void)`.
(define %void (if #f #f))

(define (%void? value) (eq? value %void))

;; Names the session's cells defined at top level, and the macros they defined: the
;; free-identifier check reads both.
(define %session-defined (make-eq-hashtable))
(define %session-macros (make-eq-hashtable))

;; The names a cell may reach (names.ss `%cell-open!`): R6RS, the Chez names chosen for cells, and
;; the few the kernel keeps for them. The cells' environment is made of these (`%cell-name?`).
(define %cell-open (make-eq-hashtable))

(define (%cell-open! names)
  (for-each (lambda (name) (hashtable-set! %cell-open name #t)) names))

;; The cells' environment, once `%open-cells!` made it; until then (and while the kernel loads
;; its own sources) code runs in the kernel's.
(define %cell-environment #f)

;; Names known to be bound for a cell: a name, once bound, stays bound. Only names of the cells'
;; environment are kept (the kernel's own sources reference names a cell cannot).
(define %visible-cache (make-eq-hashtable))

;; What the sandbox binds `name` to: 'value, 'syntax (a keyword: reading its value is an
;; error), or 'unbound. The value is read, never evaluated: an identifier macro would run.
(define (%binding-kind name)
  (guard (c [(and (condition? c) (message-condition? c)
                  (equal? (condition-message c) "variable ~:s is not bound"))
             'unbound]
            [#t 'syntax])
    (top-level-value name)
    'value))

;; Whether a cell may reference `name`: bound where it runs. The cells' environment holds only
;; the names a cell may reach (`%open-cells!`), the kernel's functions and what the session's cells
;; defined; the kernel's own sources run in the kernel's environment and reach its names.
(define (%visible? name)
  (or (hashtable-contains? %visible-cache name)
      (hashtable-contains? %session-defined name)
      (let ([visible (not (eq? (%binding-kind name) 'unbound))])
        (when (and visible (eq? (interaction-environment) %cell-environment))
          (hashtable-set! %visible-cache name #t))
        visible)))

;; The free-identifier check the kernel makes before a cell runs: the first reference
;; that is not visible, or #f. Each reference is `(name head ...)`, the heads of the lists
;; around it; a reference inside a form a session macro heads is the macro's to bind.
(define (%first-free references defines macros)
  (let loop ([references references])
    (cond
      [(null? references) #f]
      [(let ([name (caar references)] [heads (cdar references)])
         (or (memq name defines)
             (memq name macros)
             (exists (lambda (head)
                       (or (memq head macros) (hashtable-contains? %session-macros head)))
                     heads)
             (%visible? name)))
       (loop (cdr references))]
      [else (caar references)])))

;; ---------------------------------------------------------------------------------------------
;; Evaluation order, a kernel rule: a call's arguments left to right, then the function; Chez
;; in no set order, and the same for a `let`'s bindings and a `letrec`'s. So a form is not
;; evaluated as it is written: it is first expanded (`expand`, in the environment it runs in,
;; so its macros, the cell's own `define-syntax` and `syntax-rules` ones included, are
;; expanded where they are defined), which leaves Chez's few core forms; `%in-order` then binds
;; every call's arguments in order by nested `let`s, nests every `let`'s bindings and makes
;; every `letrec` a `letrec*`, through every form, whatever macro or special form (`do`,
;; named `let`, `case-lambda`, `parameterize`, `guard`) produced it; the result is evaluated
;; in the same environment. Expanding the core forms again costs about a third more compile
;; time per form; the code runs as fast (Chez's optimizer removes the `let`s).
;;
;; The expanded code names Chez's primitives as `($primitive level name)`. That form is the
;; kernel's own and never a cell's (`%cell-name?` leaves it out of the cells' environment), so
;; the code names them through `%primitive-form`: an uninterned symbol (no reader and no
;; `string->symbol` gives it back) bound to a macro whose template's `$primitive` is the
;; kernel environment's, copied into the cells' environment with the other gensyms.
;;
;; Chez writes the expanded code with a variable of the interaction environment as its bare
;; name, which would make a cell's call of a variable it names `$primitive` read as a
;; primitive. So the form is expanded with an empty, immutable interaction environment
;; (`%expansion-environment`) and in the environment it runs in: every variable of that one is
;; then written as a reference to its binding (`($top-level-value 'label)`), and a bare
;; `$primitive` head is only ever Chez's own. A macro body that runs while the form expands
;; and calls `eval` finds nothing there.
(define %expansion-environment (copy-environment (interaction-environment) #f '()))

(define %primitive-form (string->uninterned-symbol "primitive"))
(%chez-eval (list 'define-syntax %primitive-form
                  '(syntax-rules () [(_ form ...) ($primitive form ...)])))

;; It runs once every file has loaded, so it holds Chez's procedures as this file sees them (a
;; later file rebinds some of them) and dispatches with `cond` and `eq?`
;; (Chez's `case` expands to a call of `member`, which a later file rebinds behind Steel's checks).
(define %in-order
  (let ([pair? pair?] [symbol? symbol?] [null? null?] [not not] [eq? eq?] [car car] [cdr cdr]
        [cadr cadr] [cddr cddr] [caar caar] [cadar cadar] [caddr caddr] [cons cons]
        [list list] [map map] [reverse reverse] [memq memq] [gensym gensym] [fx+ fx+]
        [fx<= fx<=])
    ;; Whether an expression is the same value wherever it is evaluated.
    (define (constant? e)
      (or (not (or (pair? e) (symbol? e)))
          (and (pair? e) (memq (car e) '(quote lambda case-lambda $primitive)) #t)))
    ;; Whether evaluating it can do something or depend on what was done: anything but a
    ;; constant or a variable.
    (define (works? e) (not (or (constant? e) (symbol? e))))
    (define (in-order e)
      (if (pair? e)
          (let ([head (car e)])
            (cond
              [(eq? head 'quote) e]
              [(eq? head '$primitive) (cons %primitive-form (cdr e))]
              [(eq? head 'lambda) (cons 'lambda (cons (cadr e) (map in-order (cddr e))))]
              [(eq? head 'case-lambda)
               (cons 'case-lambda
                     (map (lambda (clause) (cons (car clause) (map in-order (cdr clause))))
                          (cdr e)))]
              [(memq head '(if begin)) (cons head (map in-order (cdr e)))]
              [(eq? head 'set!) (list 'set! (cadr e) (in-order (caddr e)))]
              [(eq? head 'let) (nested (cadr e) (map in-order (cddr e)))]
              [(memq head '(letrec letrec*))
               (cons 'letrec*
                     (cons (map (lambda (binding) (list (car binding) (in-order (cadr binding))))
                                (cadr e))
                           (map in-order (cddr e))))]
              [else (call (in-order head) (cdr e))]))
          e))
    ;; `(let ([x e] ...) body ...)` with each binding in its own `let`, in order: the names
    ;; are the expander's own, so no later binding's expression can refer to an earlier one.
    (define (nested bindings body)
      (if (or (null? bindings) (null? (cdr bindings)))
          (cons 'let
                (cons (map (lambda (binding) (list (car binding) (in-order (cadr binding))))
                           bindings)
                      body))
          (list 'let (list (list (caar bindings) (in-order (cadar bindings))))
                (nested (cdr bindings) body))))
    ;; The name a call's bound argument takes: a top-level definition's value is named after
    ;; the variable it defines, so a procedure Chez makes there is named as the variable is
    ;; (a record type's constructor, predicate and accessors), not after the binding.
    (define (argument-name function arguments)
      (if (and (pair? function) (eq? (car function) %primitive-form)
               (memq '$set-top-level-value! function)
               (pair? arguments) (pair? (car arguments)) (eq? (caar arguments) 'quote)
               (pair? (cdar arguments)) (symbol? (cadar arguments)))
          (symbol->string (cadar arguments))
          "argument"))
    ;; A call: each argument up to the last that does work, unless it is a constant, bound in
    ;; order by `let`, then the call on the bound names, where the function is evaluated last.
    (define (call function arguments)
      (let ([last (let loop ([arguments arguments] [at 0] [last -1])
                    (if (null? arguments)
                        last
                        (loop (cdr arguments) (fx+ at 1)
                              (if (works? (car arguments)) at last))))]
            [arguments* (map in-order arguments)]
            [label (argument-name function arguments)])
        (if (fx<= last 0)
            (cons function arguments*)
            (let loop ([raw arguments] [arguments arguments*] [at 0] [names '()])
              (cond
                [(null? arguments) (cons function (reverse names))]
                [(and (fx<= at last) (not (constant? (car raw))))
                 (let ([name (gensym label)])
                   (list 'let (list (list name (car arguments)))
                         (loop (cdr raw) (cdr arguments) (fx+ at 1) (cons name names))))]
                [else
                 (loop (cdr raw) (cdr arguments) (fx+ at 1) (cons (car arguments) names))])))))
    in-order))

;; Evaluates `form` in the interaction environment with the kernel's evaluation order.
(define %ordered-eval
  (let ([eval eval] [expand expand])
    (lambda (form)
      (let ([environment (interaction-environment)])
        (eval (%in-order (parameterize ([interaction-environment %expansion-environment])
                           (expand form environment)))
              environment)))))

;; The cell protocol. A cell is one call, with its text as a string:
;;
;;   (%cell-run "<text>" <kernel?>)
;;
;; `kernel?` is #t for a kernel or skill source (which `define/kw` defines in), #f for a cell.
;; The text is read by Chez's reader behind the kernel's refusals (read.ss `%read-source`), and
;; the front end (scope.ss `%cell-front-end`) gives its forms as Chez runs them, what they
;; reference, define and define as macros, and a source's call contracts. The free-identifier
;; check runs first, so a cell with a free identifier runs nothing. Then each form is evaluated
;; at top level in order; the result is the values of the last form that gave any besides one
;; void (`%form-results`), each written on its own line. An error, a read's too, ends the cell
;; and is rendered as Chez's REPL renders it (errors.ss `%condition-text`); what the cell
;; printed before it stays printed. The reply is a UTF-8 bytevector (Chez writes it as plain
;; numbers, so the text crosses intact) whose first byte says what follows: `N` no result, `V`
;; the rendered result, `E` the rendered error. What the source defines at top level and the
;; contracts it declares are kept for the host to read (`%last-load`), none when it was refused
;; before it ran.
(define %last-defines '())
(define %last-contracts '())

(define (%cell-run source kernel?)
  (set! %last-defines '())
  (set! %last-contracts '())
  (guard (c [#t (string->utf8 (string-append "E" (%condition-text c)))])
    (let*-values ([(forms references defines macros contracts)
                   (%cell-front-end (%read-source source) kernel?)])
      (set! %last-defines defines)
      (set! %last-contracts contracts)
      (let ([free (%first-free references defines macros)])
        (when free (%raise-free-identifier free)))
      ;; A reserved name the kernel's own sources define is the kernel's, never a cell's to
      ;; reference (`%publish!` keeps it out of the cells' environment).
      (let ([record (lambda (table)
                      (lambda (name)
                        (unless (and (%reserved-name? name)
                                     (not (eq? (interaction-environment) %cell-environment)))
                          (hashtable-set! table name #t))))])
        (for-each (record %session-macros) macros)
        (for-each (record %session-defined) defines))
      (let loop ([forms forms] [last '()])
        (if (null? forms)
            (if (null? last)
                (string->utf8 "N")
                (string->utf8
                  (string-append "V" (%join (%chez-map (lambda (value) (%print value 'write)) last)
                                            "\n"))))
            (loop (cdr forms)
                  (%form-results last (lambda () (%ordered-eval (car forms))))))))))

;; What the last cell protocol run read of its source, as JSON in a UTF-8 bytevector:
;; `{"defines": [name, ...], "contracts": [{"function", "keywords", "required", "optional",
;; "variadic", "usage"}, ...]}` (src/kernel/scheme/contracts.rs `Contract`).
(define (%last-load)
  (let ([string (lambda (text) (%json-written text))]
        [names (lambda (symbols)
                 (string-append
                   "[" (%join (%chez-map (lambda (name) (%json-written (symbol->string name)))
                                         symbols)
                              ",")
                   "]"))])
    (string->utf8
      (string-append
        "{\"defines\":" (names %last-defines)
        ",\"contracts\":["
        (%join
          (%chez-map
            (lambda (contract)
              (let ([name (car contract)] [keywords (cadr contract)] [counts (cddr contract)])
                (string-append
                  "{\"function\":" (string (symbol->string name))
                  ",\"keywords\":" (names keywords)
                  ",\"required\":" (number->string (car counts))
                  ",\"optional\":" (number->string (cadr counts))
                  ",\"variadic\":" (if (caddr counts) "true" "false")
                  ",\"usage\":" (string (cadddr counts)) "}")))
            %last-contracts)
          ",")
        "]}"))))

;; The values a cell (or `eval-string`) answers once `thunk`, its next form, has run, given
;; `last`, the values it answered before (a list, empty for none): the form's values, unless
;; it gave none or only the void object.
(define (%form-results last thunk)
  (%chez-call-with-values thunk
    (case-lambda
      [() last]
      [(value) (if (%void? value) last (list value))]
      [values values])))

;; ---------------------------------------------------------------------------------------------
;; The cells' environment. Its procedures run once every file has loaded, so they call Chez's own
;; procedures by the `%chez-` names, never the Steel ones a later file binds.

;; Whether a cell gets `name` of the kernel's environment: one of the names a cell may reach
;; (`%cell-open`) that the kernel's environment binds, or one of the symbols no source can spell
;; that the code the kernel writes for a cell names (the front end's gensyms, `%primitive-form`).
(define (%cell-name? name)
  (or (gensym? name)
      (not (eq? name (%chez-string->symbol (%chez-symbol->string name))))
      (and (hashtable-contains? %cell-open name)
           (not (eq? (%binding-kind name) 'unbound)))))

;; Makes the cells' environment: a copy of the kernel's names a cell gets. Run once, in the
;; kernel's environment, after the prelude and the kernel's plumbing have loaded.
(define (%open-cells!)
  (let loop ([names (environment-symbols (interaction-environment))] [kept '()])
    (cond
      [(pair? names)
       (loop (cdr names) (if (%cell-name? (car names)) (cons (car names) kept) kept))]
      [else
       ;; `environment-symbols` lists no uninterned symbol.
       (set! %cell-environment
         (copy-environment (interaction-environment) #t (cons %primitive-form kept)))])))

;; Whether `name` is reserved: it starts with `%`, as every name the kernel keeps for itself
;; does (the prelude's, kernel.ss's, the session's primitives and values, and the helpers the
;; kernel's own sources define).
(define (%reserved-name? name)
  (let ([text (%chez-symbol->string name)])
    (and (fx> (string-length text) 0) (char=? (%chez-string-ref text 0) #\%))))

;; Copies the kernel's own definitions `names` (its functions, loaded after the cells'
;; environment was made) into the cells' environment: its values (a record type's name, syntax, stays
;; the kernel's), and never a reserved name. The kernel's functions were compiled in the kernel's
;; environment and keep reaching the helpers they name there.
(define (%publish! names)
  (%chez-for-each
    (lambda (name)
      (when (and (not (%reserved-name? name)) (eq? (%binding-kind name) 'value))
        (define-top-level-value name (top-level-value name) %cell-environment)))
    names))

;; The cell protocol in the cells' environment: what a cell and a skill run under.
(define (%cells-run source kernel?)
  (parameterize ([interaction-environment %cell-environment])
    (%cell-run source kernel?)))

;; Clears every binding of the cells' environment a cell could have set, so what they held is
;; reclaimed when the session ends: Chez never reclaims an environment's bindings itself (as
;; pa-chez's sandbox clears its own).
(define (%close-cells!)
  (when %cell-environment
    (%chez-for-each
      (lambda (name)
        (guard (c [#t #f]) (set-top-level-value! name #f %cell-environment)))
      (environment-symbols %cell-environment))))
