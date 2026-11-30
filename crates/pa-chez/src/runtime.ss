;; pa-chez's Scheme-side runtime, evaluated once at boot in Chez's own interaction environment
;; (never in a sandbox). It evaluates to a vector of the procedures src/runtime.rs calls; no
;; name is defined at top level, so nothing here is reachable from a sandbox.
;;
;; Every procedure the Rust side calls returns normally: a raise that reached Chez's base
;; handler from a C entry point would end the process.
(let ()
  ;; Entry points registered by src/boot.rs with Sforeign_symbol.
  ;; The current cell's cancellation flag (0 or 1); never blocks, so not collect-safe.
  (define cancel-requested? (foreign-procedure "pa_chez_cancel_requested" () boolean))
  ;; The heap cap in bytes, 0 for none.
  (define heap-cap (foreign-procedure "pa_chez_heap_cap" () uptr))
  ;; Calls host function `index` with a locked UTF-8 bytevector. Runs Rust code that may
  ;; block, so collect-safe: this thread is deactivated for the call. The result is the reply
  ;; length, or -1 - length for an error reply; the reply waits in a thread-local slot.
  (define host-call (foreign-procedure __collect_safe "pa_chez_host_call" (uptr u8* uptr) iptr))
  ;; Copies the waiting reply into a bytevector of its length and clears the slot.
  (define host-reply-take (foreign-procedure "pa_chez_host_reply_take" (u8*) void))

  ;; Engine fuel per slice: between slices the cell checks its cancellation flag and the heap
  ;; cap, so a stop lands within one slice (well under a millisecond of work).
  (define slice-ticks 10000)

  ;; Set by the collect-request handler: the heap stayed over the cap after a full
  ;; collection. Running cells stop at their next slice boundary.
  (define over-cap? #f)

  (define (heap-over-cap?)
    (let ([cap (heap-cap)])
      (and (> cap 0) (> (bytes-allocated) cap))))

  (define (condition-text c)
    (call-with-string-output-port (lambda (p) (display-condition c p))))

  ;; Splits text into its whitespace-separated words.
  (define (words s)
    (let loop ([i 0] [start #f] [acc '()])
      (cond
        [(fx= i (string-length s))
         (reverse (if start (cons (substring s start i) acc) acc))]
        [(char-whitespace? (string-ref s i))
         (loop (fx+ i 1) #f (if start (cons (substring s start i) acc) acc))]
        [else (loop (fx+ i 1) (or start i) acc)])))

  ;; A sandbox procedure that calls host function `index`.
  (define (host-procedure index who)
    (lambda (arg)
      (unless (string? arg)
        (error who "expects a string argument" arg))
      (let ([in (string->utf8 arg)])
        (lock-object in)
        (let ([n (host-call index in (bytevector-length in))])
          (unlock-object in)
          (let ([out (make-bytevector (if (fx< n 0) (fx- -1 n) n))])
            (host-reply-take out)
            (if (fx< n 0)
                (error who "~a" (utf8->string out))
                (utf8->string out)))))))

  ;; spec: first line the whitelisted names, then one "<index> <name>" line per host function.
  ;; Returns #(0 env) or #(1 error-text-bytevector).
  (define (make-sandbox spec)
    (guard (c [#t (vector 1 (string->utf8 (condition-text c)))])
      (let* ([ip (open-input-string spec)]
             [whitelist (map string->symbol (words (get-line ip)))]
             [env (copy-environment (scheme-environment) #t whitelist)])
        (let loop ()
          (let ([line (get-line ip)])
            (unless (eof-object? line)
              (let ([w (words line)])
                (define-top-level-value (string->symbol (cadr w))
                  (host-procedure (string->number (car w)) (string->symbol (cadr w)))
                  env))
              (loop))))
        (vector 0 env))))

  ;; Clears every binding the sandbox can assign (its definitions, its redefinitions of
  ;; whitelisted names, its host procedures), so what they held is reclaimed: Chez never
  ;; reclaims an environment itself. Immutable whitelisted bindings and syntax refuse the
  ;; assignment and are skipped.
  (define (clear-sandbox env)
    (guard (c [#t #f])
      (for-each
        (lambda (s) (guard (c [#t #f]) (set-top-level-value! s #f env)))
        (environment-symbols env))))

  (define (written vals)
    (call-with-string-output-port
      (lambda (p)
        (let loop ([vals vals] [first? #t])
          (unless (null? vals)
            (unless first? (write-char #\space p))
            (write (car vals) p)
            (loop (cdr vals) #f))))))

  ;; The cell itself, run inside the engine: read and evaluate each form of src in env, then
  ;; write the last form's values. The user's code runs with env as its interaction
  ;; environment (eval, interpret and top-level-value then see the sandbox) and with the cell's
  ;; own ports. Returns (0 . text) or (1 . condition-text).
  (define (cell-body env src out err)
    (parameterize ([interaction-environment env]
                   [current-output-port out]
                   [current-error-port err]
                   [current-input-port (open-input-string "")]
                   [print-graph #t])
      (guard (c [#t (cons 1 (condition-text c))])
        (let ([ip (open-input-string src)])
          (let loop ([vals '()])
            (let ([form (read ip)])
              (if (eof-object? form)
                  (cons 0 (written vals))
                  (loop (call-with-values (lambda () (eval form env)) list)))))))))

  ;; Runs one cell. Returns #(status text out err), status 0 value, 1 raised, 2 cancelled,
  ;; 3 heap cap; the texts are UTF-8 bytevectors.
  (define (run-cell env src)
    (let ([out (open-output-string)] [err (open-output-string)])
      (define (finish status text)
        (vector status
                (string->utf8 text)
                (string->utf8 (get-output-string out))
                (string->utf8 (get-output-string err))))
      (guard (c [#t (finish 1 (condition-text c))])
        (let ([result
               (let drive ([eng (make-engine (lambda () (cell-body env src out err)))])
                 (eng slice-ticks
                      (lambda (ticks r) r)
                      (lambda (next)
                        (cond
                          [(cancel-requested?) (cons 2 "")]
                          [over-cap? (cons 3 "")]
                          [else (drive next)]))))])
          (if (fx= (car result) 3)
              (let ([before (bytes-allocated)])
                (collect (collect-maximum-generation))
                (set! over-cap? (heap-over-cap?))
                (finish 3 (format "heap cap of ~a bytes exceeded (~a bytes allocated)"
                                  (heap-cap) before)))
              (finish (car result) (cdr result)))))))

  ;; Runs in whichever thread takes the collection, with the other threads paused, so it only
  ;; records the verdict; the running cells stop themselves.
  (collect-request-handler
    (lambda ()
      (collect)
      (set! over-cap?
        (and (heap-over-cap?)
             (begin (collect (collect-maximum-generation)) (heap-over-cap?))))))

  (vector make-sandbox run-cell clear-sandbox))
