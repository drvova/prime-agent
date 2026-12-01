;; kernel.ss: the kernel's own plumbing on Chez, evaluated after the compatibility prelude in
;; every kernel sandbox (src/kernel/scheme/chez/kernel.rs). It holds what Steel's engine gets
;; from Rust: the bridge every primitive crosses, the cell's two ports, the cell runner that
;; puts a cell on them, and the call contracts' wrapper. Names here start with `%`, as the
;; prelude's do, and reach Chez's own procedures through the prelude's `%chez-` names where a
;; cell may rebind the Steel one.

;; ---------------------------------------------------------------------------------------------
;; Primitives. A primitive is one host function, `%primitive-call`, bound when the sandbox is
;; built: its argument is the primitive's name, then each argument as JSON on a line of its
;; own (compact JSON has no line break); the session binds the name to its Rust body later
;; (`KernelEngine::define_primitive`). An argument JSON cannot carry crosses as
;; `{"\u0000refused": <the gate's error>}`, which the primitive reads as that refusal. The reply's first character says what follows: `T` a
;; string, `V` void, `E` an error raised as a Generic one, `D` a Chez datum whose vectors are
;; hashes (alternating keys and values).

(define (%primitive-argument value)
  (guard (c [#t (string-append "{\"\\u0000refused\":"
                               (%json-written (%error->string (%as-steel-error c)))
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

(define (%reply-value datum)
  (cond
    [(pair? datum)
     (let loop ([items datum] [built '()])
       (if (null? items)
           (%chez-reverse built)
           (loop (cdr items) (cons (%reply-value (car items)) built))))]
    [(%chez-vector? datum)
     (let loop ([items (%chez-vector->list datum)] [table %empty-hash])
       (if (null? items)
           table
           (loop (cddr items) (%hash-set table (car items) (%reply-value (cadr items))))))]
    [else datum]))

(define (%primitive-reply reply)
  (let ([body (%chez-substring reply 1 (string-length reply))])
    (case (%chez-string-ref reply 0)
      [(#\T) body]
      [(#\V) %void]
      [(#\E) (%steel-raise 'Generic body)]
      [else (%reply-value (%chez-read (%chez-open-input-string body)))])))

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

;; A cell of the kernel: the cell protocol (core.ss `%cell-run`) on the cell's ports.
(define (%kernel-cell-run references defines macros forms)
  (parameterize ([current-output-port %cell-output] [current-error-port %cell-errors])
    (%cell-run references defines macros forms)))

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
;; ---------------------------------------------------------------------------------------------
;; Steel's closed builtins (src/kernel/scheme/confinement.rs): bound, as on Steel, to a procedure
;; that refuses every call, so a cell naming one finds it bound and calling it gets Steel's
;; refusal. The session binds each name of `closed_globals.txt` to `%closed-builtin`
;; (src/kernel/scheme/chez/kernel.rs) and records it here as a name Steel binds.

(define (%close-builtins! names)
  (%chez-for-each (lambda (name) (hashtable-set! %steel-names name #t)) names))
