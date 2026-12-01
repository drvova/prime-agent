;; core.ss: the first file of the Steel compatibility prelude (the load order is `PRELUDE` in
;; src/kernel/scheme/chez/mod.rs). It holds what every later file builds on: Chez's own
;; procedures the prelude rebinds under Steel's names, kept under reserved names first; the
;; void value; and the cell protocol with its free-identifier check.
;;
;; Reserved names. Every name the prelude defines for its own use starts with `%` (Steel's
;; kernel plumbing uses the same prefix, `%raise`, `%contract-check`). The others are Steel's own
;; names, defined to behave as Steel's do.
;;
;; Two environments. Everything here, and the kernel after it, is evaluated in the sandbox's own
;; environment, the kernel's. A cell runs in another, the cells' environment (`%open-cells!`
;; below): a copy of the names Steel binds for a cell, made once the prelude and the kernel's
;; plumbing (kernel.ss) have loaded; the session's primitives and the kernel's functions are
;; copied in as they are defined (kernel.rs), as Steel's engine binds them for a cell. The
;; prelude's and kernel.ss's reserved names are not copied, so a cell can neither name nor
;; rebind one. A binding the cell
;; changes there (`define`, `set!`) is the copy's: the procedures and macros defined here were
;; compiled against the kernel's environment and keep reading its bindings, so nothing a cell
;; defines changes how the prelude, the kernel's functions or their call checks behave. (Chez
;; resolves a macro's free identifiers in the environment it was defined in, also where a copy
;; of it is expanded.) The few helpers the front end writes into a cell's own code
;; (translate.rs) are bound under gensyms instead, which no Steel source can spell.
;;
;; Rule for every prelude file: it is evaluated in the sandbox, so it reaches only whitelisted
;; names (whitelist.txt) and what earlier files defined. Later files rebind Steel names that
;; Chez also has (`void`, `values`, `display`, `write`, `error`, ...): prelude code calls
;; Chez's versions through the `%chez-` names below, never the rebound ones, because a
;; top-level reference reads the binding current when it runs.

(define %chez-void (lambda () (if #f #f)))
(define %chez-values values)
(define %chez-call-with-values call-with-values)
(define %chez-display display)
(define %chez-write write)
(define %chez-error error)
;; Chez's `eval`: Steel's (checks.ss) refuses code nested past the kernel's depth first.
(define %chez-eval eval)

;; Steel's void: a value, not a procedure (`(void)` is an application of a non-procedure).
(define %void (if #f #f))

(define (%void? value) (eq? value %void))

;; Names the session's cells defined at top level, and the macros they defined: the
;; free-identifier check reads both.
(define %session-defined (make-eq-hashtable))
(define %session-macros (make-eq-hashtable))

;; The names Chez's whitelist exposes (set once by `%sandbox-names!` after the prelude
;; loads), and the names Steel's engine binds for a cell (names.ss). A whitelisted Chez name
;; Steel does not bind is free in a cell, as on Steel (`raise`, `assert`, `hashtable-ref`).
(define %chez-names (make-eq-hashtable))
(define %steel-names (make-eq-hashtable))

;; Chez's keywords Steel does not have (names.ss): free in a cell too.
(define %chez-only-syntax (make-eq-hashtable))

(define (%sandbox-names! names)
  (for-each (lambda (name) (hashtable-set! %chez-names name #t)) names))

;; The cells' environment, once `%open-cells!` made it; until then (and while the kernel loads
;; its own sources) code runs in the kernel's.
(define %cell-environment #f)

;; Names known to be bound for a cell: a name, once bound, stays bound. Only names of the cells'
;; environment are kept (the kernel's own sources reference names a cell cannot).
(define %visible-cache (make-eq-hashtable))

;; What the sandbox binds `name` to: 'value, 'syntax (a keyword: evaluating it is a syntax
;; error), or 'unbound.
(define (%binding-kind name)
  (guard (c [(and (condition? c) (message-condition? c)
                  (equal? (condition-message c) "variable ~:s is not bound"))
             'unbound]
            [#t 'syntax])
    (%chez-eval name)
    'value))

;; Whether a cell may reference `name`: bound, and not one of Chez's own names that Steel
;; does not have (unless a cell defined it).
(define (%visible? name)
  (or (hashtable-contains? %visible-cache name)
      (hashtable-contains? %session-defined name)
      (let ([visible (case (%binding-kind name)
                       [(unbound) #f]
                       [(syntax) (not (hashtable-contains? %chez-only-syntax name))]
                       [else (or (not (hashtable-contains? %chez-names name))
                                 (hashtable-contains? %steel-names name))])])
        (when (and visible (eq? (interaction-environment) %cell-environment))
          (hashtable-set! %visible-cache name #t))
        visible)))

;; The free-identifier check Steel's compiler makes before a cell runs: the first reference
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

;; Each form as it is evaluated; a later file replaces this (builtins.ss interns the
;; cell's string literals, as Steel's compiler keeps one copy of each constant).
(define (%cell-form form) form)

;; The cell protocol. A translated cell is one call:
;;
;;   (%cell-run '(<reference> ...) '(<defined name> ...) '(<macro name> ...) '(<form> ...))
;;
;; The references, definitions and macros are what the front end read of the cell
;; (src/kernel/scheme/chez/scope.rs). The check runs first, so a cell with a free identifier
;; runs nothing, as on Steel. Then each form is evaluated at top level in order; the result is
;; the last value that is not void. An error ends the cell and is rendered as Steel's
;; (errors.ss); what the cell printed before it stays printed. The reply is a UTF-8
;; bytevector (Chez writes it as plain numbers, so the text crosses intact) whose first byte
;; says what follows: `N` no result, `V` the rendered result, `E` the rendered error.
(define (%cell-run references defines macros forms)
  (guard (c [#t (string->utf8 (string-append "E" (%error->string (%as-steel-error c))))])
    (let ([free (%first-free references defines macros)])
      (when free (%raise-free-identifier free)))
    (for-each (lambda (name) (hashtable-set! %session-macros name #t)) macros)
    (for-each (lambda (name) (hashtable-set! %session-defined name #t)) defines)
    (let loop ([forms forms] [last %void])
      (if (null? forms)
          (if (%void? last)
              (string->utf8 "N")
              (string->utf8 (string-append "V" (%print last 'write))))
          (loop (cdr forms)
                (%chez-call-with-values
                  (lambda () (%chez-eval (%cell-form (car forms))))
                  (case-lambda
                    [() last]
                    [(value . _) (if (%void? value) last value)])))))))

;; ---------------------------------------------------------------------------------------------
;; The cells' environment. Its procedures run once every file has loaded, so they call Chez's own
;; procedures by the `%chez-` names, never the Steel ones a later file binds.

;; Whether a cell gets `name` of the kernel's environment: a keyword Steel has (not one of
;; Chez's own, not a reserved one), a value Steel binds for a cell, or one of the gensyms the
;; front end writes into a cell's code.
(define (%cell-name? name)
  (or (gensym? name)
      (case (%binding-kind name)
        [(syntax)
         (not (or (hashtable-contains? %chez-only-syntax name)
                  (%chez-char=? (%chez-string-ref (%chez-symbol->string name) 0) #\%)))]
        [(value) (hashtable-contains? %steel-names name)]
        [else #f])))

;; Makes the cells' environment: a copy of the kernel's names a cell gets. Run once, in the
;; kernel's environment, after the prelude and the kernel's plumbing have loaded.
(define (%open-cells!)
  (let loop ([names (environment-symbols (interaction-environment))] [kept '()])
    (cond
      [(pair? names)
       (loop (cdr names) (if (%cell-name? (car names)) (cons (car names) kept) kept))]
      [else
       (set! %cell-environment (copy-environment (interaction-environment) #t kept))])))

;; Copies the kernel's own definitions `names` (its functions, loaded after the cells'
;; environment was made) into the cells' environment. The kernel's sources define no syntax.
(define (%publish! names)
  (%chez-for-each
    (lambda (name)
      (define-top-level-value name (top-level-value name) %cell-environment))
    names))

;; The cell protocol in the cells' environment: what a cell and a skill run under.
(define (%cells-run references defines macros forms)
  (parameterize ([interaction-environment %cell-environment])
    (%cell-run references defines macros forms)))

;; Clears every binding of the cells' environment a cell could have set, so what they held is
;; reclaimed when the session ends: Chez never reclaims an environment's bindings itself (as
;; pa-chez's sandbox clears its own).
(define (%close-cells!)
  (when %cell-environment
    (%chez-for-each
      (lambda (name)
        (guard (c [#t #f]) (set-top-level-value! name #f %cell-environment)))
      (environment-symbols %cell-environment))))
