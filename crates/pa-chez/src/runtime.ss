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
  ;; Counts a finished slice of this many ticks against the current cell's step budget
  ;; (src/steps.rs): #t once the cell has taken more steps than its budget allows. Never blocks.
  (define step-budget-spent? (foreign-procedure "pa_chez_step_slice" (uptr) boolean))
  ;; Calls host function `index` with a locked UTF-8 bytevector. Runs Rust code that may
  ;; block, so collect-safe: this thread is deactivated for the call. The result is the reply
  ;; length, or -1 - length for an error reply; the reply waits in a thread-local slot.
  (define host-call (foreign-procedure __collect_safe "pa_chez_host_call" (uptr u8* uptr) iptr))
  ;; Copies the waiting reply into a bytevector of its length and clears the slot.
  (define host-reply-take (foreign-procedure "pa_chez_host_reply_take" (u8*) void))
  ;; The bytes in a generation (or the heap) given its `bytes-allocated` count, which can wrap
  ;; below zero to just under 2^64; such a count reads as 0, and every result is below 2^62
  ;; (src/collection.rs). Every count the runtime acts on is read through it.
  (define counted-bytes (foreign-procedure "pa_chez_generation_bytes" (uptr) uptr))
  ;; The collection policy (src/collection.rs). Called only from the collect-request handler,
  ;; while every other thread waits at the rendezvous; none blocks.
  ;; The generation to collect at this trip, each into the next, or -1 to move everything young
  ;; into the old generation; given the bytes in the young generations above 0.
  (define collect-young (foreign-procedure "pa_chez_collect_young" (uptr) iptr))
  ;; What the old generations are due, given the bytes in the old generation and the oldest:
  ;; 0 nothing, 1 a collection of the old generation into the oldest, 2 a full collection.
  (define collect-old (foreign-procedure "pa_chez_collect_old" (uptr uptr) int))
  ;; Records a full collection that left the oldest generation holding this many bytes.
  (define collect-full-done (foreign-procedure "pa_chez_collect_full_done" (uptr) void))
  (define collect-trip (foreign-procedure "pa_chez_collect_trip_bytes" () uptr))
  (define max-generation (foreign-procedure "pa_chez_collect_max_generation" () uptr))

  ;; Timer ticks per slice: at the end of each the running cell checks its cancellation flag,
  ;; the heap cap and its step budget, so a stop lands within one slice (well under a
  ;; millisecond of work).
  (define slice-ticks 10000)

  ;; Set by the collect-request handler: the heap stayed over the cap after a full
  ;; collection. Running cells stop at their next slice boundary.
  (define over-cap? #f)

  ;; Set by a cell the heap cap stopped, before it asks for a collection: the next
  ;; collect-request handler makes a full collection instead of the policy's. Only a thread
  ;; running Scheme sets it, and the handler runs only while every active thread waits at the
  ;; rendezvous, so the two never overlap.
  (define full-collection-requested? #f)

  ;; The running cell's way out on this thread: a procedure taking the cell's (status . text)
  ;; that leaves the cell at once and never returns, or #f between cells.
  (define cell-exit (make-thread-parameter #f))

  (define (generation-bytes g) (counted-bytes (bytes-allocated g)))

  (define (heap-bytes) (counted-bytes (bytes-allocated)))

  (define (heap-over-cap?)
    (let ([cap (heap-cap)])
      (and (> cap 0) (> (heap-bytes) cap))))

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

  ;; The cell itself, run by `run-cell`: read and evaluate each form of src in env, then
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
  ;; 3 heap cap, 4 step budget spent; the texts are UTF-8 bytevectors.
  ;;
  ;; The cell runs on this thread's own continuation, with a timer interrupt every slice that
  ;; checks for a stop and otherwise lets it go on. It is not run in a Chez engine: an engine
  ;; leaves its computation at every slice through a continuation, which runs the `after`
  ;; thunks of the cell's `dynamic-wind`s (and its `before` thunks on resuming) outside the
  ;; engine, with no timer: a thunk that never returns would keep a stopped cell forever, and
  ;; every thunk would run once per slice. A cell leaves through `cell-exit` (also when it
  ;; finishes): the winders, the exception handlers and the parameters the cell's run sets
  ;; are put back as they were before it, and none of the cell's own `after` thunks run, so a
  ;; stop lands within one slice whatever the cell was doing. The printer's parameters are
  ;; put back too: Chez's own procedures set them for their extent (`number->string` and
  ;; `format` set `print-radix`), and one stopped there would otherwise leave every later
  ;; cell's value and error written in its radix. Going through the current
  ;; cell's exit also means a continuation an earlier cell kept, and calls again, ends in this
  ;; cell's run, never in the earlier one's long-returned foreign call.
  (define (run-cell env src)
    (let ([out (open-output-string)] [err (open-output-string)])
      (define (finish status text)
        (vector status
                (string->utf8 text)
                (string->utf8 (get-output-string out))
                (string->utf8 (get-output-string err))))
      (let ([winders (#%$current-winders)]
            [handlers (#%$current-handler-stack)]
            [interaction (interaction-environment)]
            [output (current-output-port)]
            [errors (current-error-port)]
            [input (current-input-port)]
            [graph (print-graph)]
            [radix (print-radix)]
            [precision (print-precision)]
            [depth (print-level)]
            [items (print-length)]
            [gensyms (print-gensym)]
            [unicode (print-unicode)]
            [timer (timer-interrupt-handler)])
        (let ([result
               (call/cc
                 (lambda (leave)
                   (cell-exit
                     (lambda (result)
                       (set-timer 0)
                       (#%$current-winders winders)
                       (leave result)))
                   (timer-interrupt-handler
                     (lambda ()
                       (cond
                         [(cancel-requested?) ((cell-exit) (cons 2 ""))]
                         [over-cap? ((cell-exit) (cons 3 ""))]
                         [(step-budget-spent? slice-ticks) ((cell-exit) (cons 4 ""))]
                         [else (set-timer slice-ticks)])))
                   (set-timer slice-ticks)
                   ;; The exit is read once the body is done: a continuation of this cell
                   ;; called in a later one leaves through the later one's.
                   (let ([done (guard (c [#t (cons 1 (condition-text c))])
                                 (cell-body env src out err))])
                     ((cell-exit) done))))])
          (cell-exit #f)
          (timer-interrupt-handler timer)
          (#%$current-handler-stack handlers)
          (interaction-environment interaction)
          (current-output-port output)
          (current-error-port errors)
          (current-input-port input)
          (print-graph graph)
          (print-radix radix)
          (print-precision precision)
          (print-level depth)
          (print-length items)
          (print-gensym gensyms)
          (print-unicode unicode)
          ;; A cell the cap stopped asks for a full collection, which reclaims what it built
          ;; and renews the verdict. It cannot collect itself: Chez refuses `collect` while
          ;; another thread is active, and that raise would end the process. The collection
          ;; is made by the collect-request handler at the rendezvous, where collecting with
          ;; several threads active is allowed; `collect-rendezvous` returns once it is done.
          (if (fx= (car result) 3)
              (let ([before (heap-bytes)])
                (set! full-collection-requested? #t)
                (collect-rendezvous)
                (finish 3 (format "heap cap of ~a bytes exceeded (~a bytes allocated)"
                                  (heap-cap) before)))
              (finish (car result) (cdr result)))))))

  ;; The lowest generation whose survivors a collection marks in place rather than copies:
  ;; above every generation, so all are copied. Copying a dense live set costs less than marking
  ;; it, but needs room for the copy.
  (define copy-every-generation (fx+ (max-generation) 1))

  ;; A weak pair whose car is an object only it refers to, kept in the oldest generation: any
  ;; collection of the oldest generation empties it, the runtime's own and one it did not make
  ;; (a sandbox given `collect`), and nothing else does. The handler checks it before each of
  ;; its collections, so the policy's record of the oldest generation's live data, which only
  ;; a full collection measures, never misses one.
  (define oldest-witness (weak-cons #f '()))

  ;; A collection of every generation into the oldest, recorded with the policy. The new
  ;; witness's object is live across the collection, which moves it to the oldest generation.
  (define (collect-full)
    (let ([g (collect-maximum-generation)] [witness (list 'oldest)])
      (collect g g)
      (set! oldest-witness (weak-cons witness '()))
      (collect-full-done (generation-bytes g))))

  ;; The heap cap's full collection: the oldest generation's survivors are marked in place, so
  ;; it needs no room for a copy of the live data while the heap is over the cap.
  (define (collect-full-in-place)
    (in-place-minimum-generation (collect-maximum-generation))
    (collect-full)
    (in-place-minimum-generation copy-every-generation))

  ;; Runs in whichever thread takes the collection, with the other threads paused, so it only
  ;; records the heap cap's verdict; the running cells stop themselves. It is the only place
  ;; the runtime collects once threads run cells (besides the one collection at boot below):
  ;; `collect` refuses to run while more than one thread is active anywhere else. What it
  ;; collects is the policy's (src/collection.rs): young generations at each trip, everything
  ;; young into the old generation once the young ones are large, the old generation into the
  ;; oldest once it is large, and the oldest generation only once it has grown; or everything,
  ;; in place, when the heap is over the cap or a cell the cap stopped asked for it; or
  ;; everything, when a collection the runtime did not make collected the oldest generation
  ;; and its live data has to be measured again.
  ;;
  ;; The thread that takes the collection may be any session's cell, so the handler never
  ;; raises into it: a failure of the policy's collections makes a full collection instead
  ;; (recorded with the policy like any other), or, if that fails too, none at this trip. The
  ;; heap cap's verdict reads only counts `counted-bytes` accepts whatever they are.
  (collect-maximum-generation (max-generation))
  (in-place-minimum-generation copy-every-generation)
  (collect-trip-bytes (collect-trip))
  (collect-request-handler
    (lambda ()
      (guard (c [#t (guard (c [#t #f])
                      (in-place-minimum-generation copy-every-generation)
                      (collect-full))])
        (cond
          [full-collection-requested?
           (set! full-collection-requested? #f)
           (collect-full-in-place)]
          [(bwp-object? (car oldest-witness))
           (if (heap-over-cap?) (collect-full-in-place) (collect-full))]
          [else
           (let* ([oldest (collect-maximum-generation)]
                  [old (fx- oldest 1)]
                  [young (let loop ([g 1] [n 0])
                           (if (fx= g old) n (loop (fx+ g 1) (+ n (generation-bytes g)))))]
                  [g (collect-young young)])
             (if (fx< g 0)
                 (collect (fx- old 1) old old)
                 (collect g 1 (fx+ g 1)))
             (let ([due (collect-old (generation-bytes old) (generation-bytes oldest))])
               (cond
                 [(heap-over-cap?) (collect-full-in-place)]
                 [(fx= due 2) (collect-full)]
                 [(fx= due 1) (collect old 1 oldest)])))]))
      (set! over-cap? (heap-over-cap?))))
  ;; At boot, while this is the only thread that runs Scheme: places the first witness and
  ;; measures the oldest generation, so no collection of it goes unrecorded from the start.
  (collect-full)

  ;; What the compiler does for every sandbox's code, set here on the base thread that every
  ;; thread activated later copies its parameters from. A session's engine compiles its whole
  ;; prelude and kernel (about 250 kB of Scheme) before its first cell, so compile time is on
  ;; a session's start. Neither setting changes what code does: inspector information (free
  ;; variable names and source for `inspect`, which nothing here reads) and type recovery (a
  ;; pass that drops type checks it proves redundant) make up about a quarter of that compile.
  ;; A cell cannot set either: the compiler's parameters are closed to it.
  (generate-inspector-information #f)
  (enable-type-recovery #f)

  (vector make-sandbox run-cell clear-sandbox))
