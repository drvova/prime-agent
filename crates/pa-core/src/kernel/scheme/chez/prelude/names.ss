;; names.ss: the last file of the prelude. It names what a cell may reach: the cells'
;; environment is made of these names as the kernel's environment binds them (core.ss
;; `%open-cells!`), with the kernel's functions copied in as they are defined. A name left out
;; is unbound in a cell, so the free-identifier check refuses a cell that references it before
;; any of the cell runs. `open_globals.txt` pins the result
;; (`a_cell_can_reach_only_the_names_on_the_open_list`): a name added here, or one a Chez
;; upgrade or a prelude change binds differently, needs a decision recorded with it.
;;
;; Left out on purpose, and why (the whitelist, whitelist.txt, has what only the kernel needs):
;; - files, processes, the environment and the daemon's own ports: R6RS's file and process
;;   procedures are not in the sandbox at all; `command-line`, `open-input-file` and
;;   `open-output-file` are left out here.
;; - other environments and the expander: `interaction-environment`, `copy-environment`,
;;   `environment-symbols`, `top-level-value` and its family, `expand`, `$primitive`.
;; - `gensym` and `gensym?`: a gensym's unique name can spell the kernel's own gensyms.
;; - `get-datum` and `read-token`: they read without the kernel's refusals (`read` reads behind
;;   them, read.ss).
;; - `format`, `printf`, `fprintf`, `errorf`, `assertion-violationf`, `display-condition` and
;;   `format-condition?`: a format directive's field width is unbounded (checks.ss).
;; - `current-time`, `current-date` and their accessors: the kernel's `(clock)` reads the time.
;; - `random`: its generator's state is the process's, shared by every session.
;; - `make-weak-eq-hashtable`: what it holds depends on when the collector runs.
;; - `set-car!`, `set-cdr!`, `string-set!`, `string-fill!`, `string-truncate!`, `append!`,
;;   `reverse!`, `sort!`: they change a pair or string in place, and R6RS's `(rnrs)` leaves them
;;   out (`(rnrs mutable-pairs)`, `(rnrs mutable-strings)`).
;; - `warning`: Chez's handler for it writes to the console's port.
;; - `set-textual-port-output-size!`: the kernel's ports.
;; - Chez's other spellings of what R6RS has (`andmap`, `ormap`, `list*`, `receive`, `-1+`,
;;   `merge-sort`, `delay-force`, `make-promise`, `fx<` and the other unsuffixed fixnum
;;   comparisons, `fxquotient`, `fxremainder`, `flonum->fixnum`) and names nothing uses
;;   (`enumerate`, `exact-rational?`, `immutable-string?`, `string->immutable-string`,
;;   `vector->immutable-vector`, `string-null?`, `pretty-print`, `procedure-arity-mask`).

(%cell-open!
  '(
    ;; Syntax: R6RS's and Chez's `fluid-let` and `record-case` (`void` is the kernel's, define.ss).
    ... => _ and assert begin case case-lambda cond define define-record-type define-syntax
    define-values delay do else fields fluid-let guard immutable lambda let let* let*-values
    let-syntax let-values letrec letrec* letrec-syntax mutable nongenerative opaque or
    parameterize parent protocol quasiquote quasisyntax quote record-case
    record-constructor-descriptor record-type-descriptor sealed set! syntax syntax-case
    syntax-rules unless unquote unquote-splicing unsyntax unsyntax-splicing void when
    with-syntax
    ;; R6RS procedures (some are the prelude's, guarded or with a deprecated form kept for one
    ;; release: `error`, `sort`, `read`, `expt`, `make-vector`, ...).
    * + - / < <= = > >= abs acos angle append apply asin assertion-violation
    assertion-violation? assoc assp assq assv atan bitwise-and bitwise-arithmetic-shift
    bitwise-arithmetic-shift-left bitwise-arithmetic-shift-right bitwise-bit-count bitwise-ior
    bitwise-length bitwise-not bitwise-xor boolean=? boolean? bound-identifier=?
    bytevector->u8-list bytevector-copy bytevector-length bytevector-u8-ref bytevector-u8-set!
    bytevector=? bytevector? caaaar caaadr caaar caadar caaddr caadr caar cadaar cadadr cadar
    caddar cadddr caddr cadr call-with-current-continuation call-with-port
    call-with-string-output-port call-with-values call/cc car cdaaar cdaadr cdaar cdadar cdaddr
    cdadr cdar cddaar cddadr cddar cdddar cddddr cdddr cddr cdr ceiling char->integer
    char-alphabetic? char-ci<=? char-ci<? char-ci=? char-ci>=? char-ci>? char-downcase
    char-foldcase char-lower-case? char-numeric? char-upcase char-upper-case? char-whitespace?
    char<=? char<? char=? char>=? char>? char? close-input-port close-output-port close-port
    complex? condition condition-irritants condition-message condition-who condition? cons cons*
    cos current-error-port current-input-port current-output-port datum->syntax denominator
    display div div-and-mod div0 dynamic-wind eof-object eof-object? eq? equal-hash equal? eqv?
    error error? even? exact exact-integer-sqrt exact? exists exp expt filter find finite?
    fixnum->flonum fixnum? fl* fl+ fl- fl/ flonum? floor flush-output-port fold-left fold-right
    for-all for-each free-identifier=? fx* fx+ fx- gcd generate-temporaries get-char get-line
    get-string-all get-u8 hashtable-clear! hashtable-contains? hashtable-copy hashtable-delete!
    hashtable-entries hashtable-keys hashtable-mutable? hashtable-ref hashtable-set!
    hashtable-size hashtable-update! hashtable? i/o-error? identifier? if imag-part inexact
    inexact? infinite? input-port? integer->char integer? irritants-condition? lcm length
    lexical-violation? list list->string list->vector list-ref list-sort list-tail list? log
    lookahead-u8 magnitude make-bytevector make-custom-textual-output-port make-eq-hashtable
    make-eqv-hashtable make-error make-hashtable make-irritants-condition make-message-condition
    make-polar make-rectangular make-string make-vector make-who-condition map max member memp
    memq memv message-condition? min mod mod0 nan? negative? newline not null? number->string
    number? numerator odd? open-bytevector-input-port open-bytevector-output-port
    open-string-input-port open-string-output-port output-port? pair? partition peek-char
    port-position port? positive? procedure? put-bytevector put-char put-string put-u8 raise
    raise-continuable rational? rationalize read read-char real-part real? record? remove remp
    remq remv reverse round serious-condition? set-port-position! simple-conditions sin sqrt
    string string->list string->number string->symbol string->utf8 string-append string-ci<=?
    string-ci<? string-ci=? string-ci>=? string-ci>? string-copy string-downcase string-foldcase
    string-for-each string-hash string-length string-ref string-titlecase string-upcase
    string<=? string<? string=? string>=? string>? string? substring symbol->string symbol-hash
    symbol=? symbol? syntax->datum syntax-violation syntax-violation? tan textual-port? truncate
    u8-list->bytevector undefined-violation? utf8->string values vector vector->list
    vector-fill! vector-for-each vector-length vector-map vector-ref vector-set! vector-sort
    vector-sort! vector? violation? warning? who-condition? with-exception-handler write
    write-char zero?
    ;; R5RS's names R6RS kept outside `(rnrs)`, and the pure Chez extras chosen for cells
    ;; (`iota` and `make-list` behind the count guard, checks.ss).
    1+ 1- add1 box box? eval exact->inexact exact-integer? force get-output-string
    hashtable-values inexact->exact iota last-pair list-copy list-head make-list make-parameter
    modulo open-input-string open-output-string quotient remainder set-box! sort square
    string->uninterned-symbol sub1 unbox vector-copy with-output-to-string
    ;; Deprecated for one release, each with a notice (define.ss): `struct`, which defines a
    ;; record type, and `with-handler`, which is a `guard`.
    struct with-handler
    ;; The kernel's: `eval-string` runs text as a cell (kernel.ss), and `time/sleep-ms` waits in
    ;; the host until the cell is stopped (builtins.ss).
    eval-string time/sleep-ms))
