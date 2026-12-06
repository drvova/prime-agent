;; kernel.ss: the kernel's own plumbing on Chez, evaluated after the compatibility prelude in
;; every kernel sandbox (src/kernel/scheme/chez/kernel.rs). It holds what Steel's engine gets
;; from Rust: the bridge every primitive crosses, the cell's two ports, the cell runner that
;; puts a cell on them, and the call contracts' wrapper. It is evaluated in the kernel's own
;; environment before the cells' is made (core.ss `%open-cells!`). Names here start with `%`, as
;; the prelude's do, so no cell reaches them, and reach Chez's own procedures through the
;; prelude's `%chez-` names where the prelude binds a Steel one under Chez's name.

;; ---------------------------------------------------------------------------------------------
;; Primitives. A primitive is one host function, `%primitive-call`, bound when the sandbox is
;; built: its argument is the primitive's name, then each argument as JSON on a line of its
;; own (compact JSON has no line break); the session binds the name to its Rust body later
;; (`KernelEngine::define_primitive`). An argument JSON cannot carry crosses as
;; `{"\u0000refused": <the gate's error>}`, which the primitive reads as that refusal. The
;; reply's first character says what follows: `T` a string, `V` void, `E` an error (its text
;; raised as `%raise-text` raises it), `D` a Chez datum: the kernel API's data, an object an
;; alist with symbol keys and null the symbol `null` (json.ss).

(define (%primitive-argument value)
  (guard (c [#t (string-append "{\"\\u0000refused\":"
                               (%json-written (%condition-raise-text c))
                               "}")])
    (%json-gate value)
    (%json-written value)))

(define (%primitive-request name arguments)
  (call-with-string-output-port
    (lambda (port)
      (put-string port name)
      (let loop ([arguments arguments])
        (unless (null? arguments)
          (put-char port #\newline)
          (put-string port (%primitive-argument (car arguments)))
          (loop (cdr arguments)))))))

(define (%primitive-reply reply)
  (let ([body (%chez-substring reply 1 (string-length reply))])
    (case (%chez-string-ref reply 0)
      [(#\T) body]
      [(#\V) %void]
      [(#\E) (%raise-text body)]
      [else (%chez-read (%chez-open-input-string body))])))

;; The procedure a primitive's name is bound to.
(define (%primitive name)
  (lambda arguments
    (%primitive-reply (%primitive-call (%primitive-request name arguments)))))

;; ---------------------------------------------------------------------------------------------
;; The cell's ports. What a cell prints goes to the running cell as it is written (the ports
;; keep no buffer), through the session's `%cell-write` primitive.

(define (%cell-port stream)
  (let ([port (make-custom-textual-output-port
                stream
                (lambda (text start count)
                  (%cell-write stream (%chez-substring text start (+ start count)))
                  count)
                #f #f #f)])
    (set-textual-port-output-size! port 0)
    port))

(define %cell-output (%cell-port "out"))
(define %cell-errors (%cell-port "err"))
(set! %shared-ports (list %cell-output %cell-errors))

;; The running fan-out's scheduler (src/kernel/scheme/scheduler/fan_out.scm), #f outside one.
(define %current-fan #f)

;; Cells parked in the background (src/kernel/scheme/cell/parking.rs), by id as a symbol: each
;; one's continuation, which goes on with the reply its wait gets.
(define %parked-cells (make-eq-hashtable))

;; Where the cell on the engine leaves to when it parks, and whether it is leaving so: the
;; extents it leaves are entered again when it goes on (a fan-out keeps its requests in flight).
(define %park-exit #f)
(define %cell-parking #f)

;; Park the running cell `id` (a string): it leaves the engine here, and its wait returns the
;; reply it is resumed with (`%kernel-cell-resume`).
(define (%cell-park id)
  (call/cc (lambda (continuation)
             (set! %cell-parking #t)
             (%park-exit (cons id continuation)))))

;; Run `run`, a cell or a parked cell going on, as the engine's stretch: its cell protocol reply,
;; or "P" once the cell parked, its continuation kept. A parked cell that goes on and ends gives
;; its reply through the stretch that resumed it (pa-chez's `cell-exit`).
(define (%cell-stretch run)
  (let ([left (call/cc (lambda (exit) (set! %park-exit exit) (run)))])
    (set! %cell-parking #f)
    (if (pair? left)
        (begin
          (hashtable-set! %parked-cells (%chez-string->symbol (car left)) (cdr left))
          (string->utf8 "P"))
        left)))

;; A cell of the kernel: the cell protocol in the cells' environment (core.ss `%cells-run`) on
;; the cell's ports, outside any fan-out: a cell stopped inside one leaves without unwinding.
(define (%kernel-cell-run source kernel?)
  (set! %current-fan #f)
  (parameterize ([current-output-port %cell-output] [current-error-port %cell-errors])
    (%cell-stretch (lambda () (%cells-run source kernel?)))))

;; A parked cell's next stretch: `payload` is its id, a line break and its wait's reply, which it
;; goes on with; its id alone drops it (it was stopped while parked). Its continuation re-enters
;; its own fan-out, if it parked in one.
(define (%kernel-cell-resume payload kernel?)
  (let* ([length (string-length payload)]
         [at (let find ([at 0])
               (cond
                 [(fx= at length) #f]
                 [(char=? (%chez-string-ref payload at) #\newline) at]
                 [else (find (fx+ at 1))]))]
         [id (%chez-string->symbol (if at (%chez-substring payload 0 at) payload))]
         [continuation (hashtable-ref %parked-cells id #f)])
    (hashtable-delete! %parked-cells id)
    (set! %current-fan #f)
    (if (and at continuation)
        (let ([reply (%chez-substring payload (fx+ at 1) length)])
          (parameterize ([current-output-port %cell-output] [current-error-port %cell-errors])
            (%cell-stretch (lambda () (continuation reply)))))
        (string->utf8 "N"))))

;; The names the session's cells have defined, one per line, as a bytevector (the cell
;; protocol's reply form).
(define (%session-defined-names)
  (string->utf8
    (call-with-string-output-port
      (lambda (port)
        (%chez-for-each
          (lambda (name) (put-string port (%chez-symbol->string name)) (put-char port #\newline))
          (%chez-vector->list (hashtable-keys %session-defined)))))))

;; ---------------------------------------------------------------------------------------------
;; Call contracts (src/kernel/scheme/contracts.rs): `inner` behind the check of what its
;; definition declares. The check itself is the session's `%contract-refusal` primitive, given
;; each argument's symbol name, or #f for any other value.

(define (%contract-names values)
  (let loop ([values values] [names '()])
    (if (null? values)
        (%chez-reverse names)
        (loop (cdr values)
              (cons (and (symbol? (car values)) (%chez-symbol->string (car values))) names)))))

(define (%contract function keywords required optional variadic usage inner)
  (let ([keywords (%contract-names keywords)])
    (lambda arguments
      (%contract-refusal function keywords required optional variadic usage
                         (%contract-names arguments))
      (%chez-apply inner arguments))))

;; A skill's function behind its contract (`%contract`), bound where the skill defined it: the
;; cells' environment (kernel.rs `ChezEngine::load_in`).
(define (%contract-in-cells! name function)
  (define-top-level-value name function %cell-environment))
;; ---------------------------------------------------------------------------------------------
;; `eval-string`: the source read and lowered as a cell's (core.ss `%cell-run`), its forms run as
;; a cell's do, in the running cell.

(define (eval-string source)
  (%check-string 'eval-string source)
  (let-values ([(forms references defines macros contracts)
                (%cell-front-end (%read-source source) #f)])
    (let ([free (%first-free references defines macros)])
      (when free (%raise-free-identifier free)))
    (%chez-for-each (lambda (name) (hashtable-set! %session-macros name #t)) macros)
    (%chez-for-each (lambda (name) (hashtable-set! %session-defined name #t)) defines)
    (let loop ([forms forms] [last '()])
      (if (null? forms)
          (if (null? last) %void (apply %chez-values last))
          (loop (cdr forms)
                (%form-results last (lambda () (%ordered-eval (car forms)))))))))
