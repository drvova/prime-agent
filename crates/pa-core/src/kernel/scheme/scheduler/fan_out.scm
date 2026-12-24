;; The host bridge and the kernel's cooperative scheduler (src/kernel/scheme/scheduler.rs).
;;
;; Every host function sends its request through `%host-request`: a submit (`%host-submit`, a
;; ticket) and a wait for its reply (`%host-await-any`). Outside a fan-out the cell waits for
;; that one reply. Inside one (`par-map`, `par`) each task runs on the cell's thread until it
;; sends a request; the task then parks under the request's ticket and the next task runs,
;; and once none can run the scheduler waits for whichever parked request answers first and
;; resumes its task. One task runs at a time, so tasks interleave only at their requests. The
;; running fan-out is `%current-fan` (chez/kernel.ss), which each cell starts without however
;; the last cell left.

;; Send `payload` as the host request `type` and return its reply's value, or raise its error
;; (a refusal's text, raised with its leading word as the who).
(define (%host-request type payload)
  (let* ([payload (value->jsexpr-string payload)]
         [reply (if %current-fan
                    (%fan-request %current-fan type payload)
                    (%json-decode (%await-any (list (%host-submit type payload)))))])
    (cond
      [(assq 'error reply) => (lambda (refusal) (%raise (cdr refusal)))]
      [else (cdr (assq 'value reply))])))

;; Wait for one of `tickets` and return its reply's JSON. A cell in the background parks
;; instead (`P<id>`, src/kernel/scheme/cell/parking.rs): it leaves the engine and goes on here
;; with the reply once it has one.
(define (%await-any tickets)
  (let ([reply (%host-await-any tickets)])
    (if (char=? (string-ref reply 0) #\P)
        (%cell-park (substring reply 1 (string-length reply)))
        reply)))

;; A fan-out's scheduler. Its queues hold entries in the order they are served.
(define-record-type (%fan %make-fan %fan?)
  (fields
    ;; The steps ready to run: (index . thunk).
    (mutable ready %fan-ready %fan-ready-set!)
    ;; The parked tasks: (ticket index . continuation).
    (mutable parked %fan-parked %fan-parked-set!)
    ;; The tasks waiting for a free slot: (index type payload . continuation).
    (mutable waiting %fan-waiting %fan-waiting-set!)
    ;; The scheduler's continuation for the step that runs, and that step's task.
    (mutable leave %fan-leave %fan-leave-set!)
    (mutable running %fan-running %fan-running-set!)
    ;; Each task's outcome, #f until it ends: (ok . value) or (error . condition).
    (immutable outcomes %fan-outcomes)
    ;; When each task started and ended (`%now-nanoseconds`), #f before, for the cell's
    ;; result card.
    (immutable started %fan-started)
    (immutable ended %fan-ended)
    ;; Each task's output and error ports, written out in task order.
    (immutable ports %fan-ports)
    (mutable written %fan-written %fan-written-set!)
    ;; The first task in order that failed, #f for none; without settle:, the tasks after it
    ;; are stopped.
    (mutable failed %fan-failed %fan-failed-set!)
    (immutable settle? %fan-settle?)
    ;; The most requests in flight at once, and how many are.
    (immutable limit %fan-limit)
    (mutable in-flight %fan-in-flight %fan-in-flight-set!)
    ;; Requests sent while another of the fan-out's was in flight (adoption counts only).
    (mutable overlapped %fan-overlapped %fan-overlapped-set!)))

;; The session's `kernelHostConcurrency`: the most host requests one fan-out has in flight.
(define (%host-concurrency-limit)
  (let ([limit (and (string? %host-concurrency) (string->number %host-concurrency))])
    (if (and limit (exact? limit) (integer? limit) (positive? limit)) limit 8)))

;; Whether task `index`'s work still counts: no task before it failed (without settle:).
(define (%fan-live? fan index)
  (let ([failed (%fan-failed fan)])
    (or (not failed) (<= index failed))))

;; Queue a step of task `index`.
(define (%fan-ready! fan index thunk)
  (%fan-ready-set! fan (append (%fan-ready fan) (list (cons index thunk)))))

;; Send the request of a task that has a slot, and park the task under its ticket.
(define (%fan-send! fan index type payload continuation)
  (let ([ticket (exact (%host-submit type payload))])
    (when (positive? (%fan-in-flight fan))
      (%fan-overlapped-set! fan (+ 1 (%fan-overlapped fan))))
    (%fan-in-flight-set! fan (+ 1 (%fan-in-flight fan)))
    (%fan-parked-set! fan (cons (cons ticket (cons index continuation)) (%fan-parked fan)))))

;; Hand each free slot to the first task waiting for one.
(define (%fan-fill! fan)
  (let ([waiting (%fan-waiting fan)])
    (when (and (pair? waiting) (< (%fan-in-flight fan) (%fan-limit fan)))
      (%fan-waiting-set! fan (cdr waiting))
      (let ([next (car waiting)])
        (%fan-send! fan (car next) (cadr next) (caddr next) (cdddr next)))
      (%fan-fill! fan))))

;; The request `type` of the running task: it parks until the reply, which it returns.
(define (%fan-request fan type payload)
  (call/cc
    (lambda (continuation)
      (let ([index (%fan-running fan)])
        (if (< (%fan-in-flight fan) (%fan-limit fan))
            (%fan-send! fan index type payload continuation)
            (%fan-waiting-set! fan (append (%fan-waiting fan)
                                           (list (cons index (cons type (cons payload continuation))))))))
      ((%fan-leave fan) #f))))

;; Write out, in task order, the output of each task that ended after every task before it.
(define (%fan-write! fan output errors upto)
  (let loop ()
    (let ([at (%fan-written fan)])
      (when (and (< at (vector-length (%fan-outcomes fan)))
                 (or (not upto) (vector-ref (%fan-outcomes fan) at)))
        (let ([ports (vector-ref (%fan-ports fan) at)])
          (put-string output (%chez-get-output-string (car ports)))
          (put-string errors (%chez-get-output-string (cdr ports))))
        (%fan-written-set! fan (+ at 1))
        (loop)))))

;; Task `index` ended with `outcome`. A failure, without settle:, stops every task after it:
;; their requests are withdrawn and they never run again.
(define (%fan-ended! fan index outcome)
  (vector-set! (%fan-outcomes fan) index outcome)
  (vector-set! (%fan-ended fan) index (%now-nanoseconds))
  (when (and (eq? (car outcome) 'error) (not (%fan-settle? fan)) (%fan-live? fan index))
    (%fan-failed-set! fan index)
    (let-values ([(stopped kept)
                  (partition (lambda (entry) (> (cadr entry) index)) (%fan-parked fan))])
      (%fan-parked-set! fan kept)
      (unless (null? stopped)
        (%fan-in-flight-set! fan (- (%fan-in-flight fan) (length stopped)))
        (%host-withdraw (map car stopped))))
    (%fan-waiting-set! fan (filter (lambda (entry) (<= (car entry) index)) (%fan-waiting fan)))
    ;; The withdrawn requests' slots go to the tasks before it still waiting for one.
    (%fan-fill! fan)))

;; The step that starts task `index`: `thunk` on the task's own ports, its value or the
;; condition it raised kept as its outcome.
(define (%fan-task fan index thunk)
  (lambda ()
    (vector-set! (%fan-started fan) index (%now-nanoseconds))
    (let* ([ports (vector-ref (%fan-ports fan) index)]
           [outcome (guard (condition [#t (cons 'error condition)])
                      (parameterize ([current-output-port (car ports)]
                                     [current-error-port (cdr ports)])
                        (cons 'ok (thunk))))])
      (%fan-ended! fan index outcome)
      ((%fan-leave fan) #f))))

;; Run the fan-out's steps until every task has ended or been stopped, writing out the tasks'
;; output in task order as it goes.
(define (%fan-drive! fan output errors)
  (let loop ()
    (let ([ready (%fan-ready fan)])
      (cond
        [(pair? ready)
         (%fan-ready-set! fan (cdr ready))
         (when (%fan-live? fan (caar ready))
           (%fan-running-set! fan (caar ready))
           (call/cc (lambda (back) (%fan-leave-set! fan back) ((cdar ready))))
           (%fan-running-set! fan #f)
           (%fan-write! fan output errors #t))
         (loop)]
        [(pair? (%fan-parked fan))
         (let* ([reply (%json-decode (%await-any (map car (%fan-parked fan))))]
                [entry (assv (exact (cdr (assq 'ticket reply))) (%fan-parked fan))])
           (%fan-parked-set! fan (remq entry (%fan-parked fan)))
           (%fan-in-flight-set! fan (- (%fan-in-flight fan) 1))
           (%fan-fill! fan)
           (let ([continuation (cddr entry)])
             (%fan-ready! fan (cadr entry) (lambda () (continuation reply)))))
         (loop)]
        [else (void)]))))

;; Each task of `fan` as the cell's result card shows it: #(status milliseconds), the status
;; "ok", "error", or "stopped" for a task a failure before it stopped (its time until then)
;; and one that never ran (no time).
(define (%fan-card fan)
  (let ([now (%now-nanoseconds)])
    (let loop ([at (- (vector-length (%fan-outcomes fan)) 1)] [tasks '()])
      (if (< at 0)
          tasks
          (let ([outcome (vector-ref (%fan-outcomes fan) at)]
                [started (vector-ref (%fan-started fan) at)])
            (loop (- at 1)
                  (cons (vector (if outcome (symbol->string (car outcome)) "stopped")
                                (if started
                                    (div (- (or (vector-ref (%fan-ended fan) at) now) started)
                                         1000000)
                                    0))
                        tasks)))))))

;; Run `thunks` as the tasks of one fan-out named `kind` on the cell's result card ("par-map",
;; "par", or "map" when the kernel chose it: a `map` of a read-only host function) and return
;; their outcomes in order, each
;; (ok . value) or (error . condition). Without `settle?`, the first task in order that fails
;; stops every task after it, and its condition is raised once the tasks before it end.
;; Requests still in flight when the fan-out is left another way (a continuation that
;; escapes it) are withdrawn; a cell that parks keeps them (chez/kernel.ss `%cell-parking`).
(define (%fan-run thunks settle? kind)
  (let* ([count (length thunks)]
         [fan (%make-fan '() '() '() #f #f
                         (make-vector count #f)
                         (make-vector count #f)
                         (make-vector count #f)
                         (let ([ports (make-vector count #f)])
                           (do ([at 0 (+ at 1)]) ((= at count) ports)
                             (vector-set! ports at (cons (%chez-open-output-string)
                                                         (%chez-open-output-string)))))
                         0 #f settle? (%host-concurrency-limit) 0 0)]
         [output (current-output-port)]
         [errors (current-error-port)])
    (let loop ([thunks thunks] [index 0])
      (unless (null? thunks)
        (%fan-ready! fan index (%fan-task fan index (car thunks)))
        (loop (cdr thunks) (+ index 1))))
    (dynamic-wind
      (lambda () #f)
      (lambda ()
        (fluid-let ([%current-fan fan])
          (%fan-drive! fan output errors)))
      (lambda ()
        (let ([parked (%fan-parked fan)])
          ;; A cell that parks in the background leaves the fan-out to go on in it later.
          (unless (or %cell-parking (null? parked))
            (%fan-parked-set! fan '())
            (%host-withdraw (map car parked))))))
    (%fan-write! fan output errors #f)
    (%fan-out-note count (%fan-overlapped fan) (if (%fan-failed fan) 1 0) kind (%fan-card fan))
    (let ([failed (%fan-failed fan)])
      (when failed
        (raise (cdr (vector-ref (%fan-outcomes fan) failed)))))
    (vector->list (%fan-outcomes fan))))

;; An outcome as settle: returns it: ((ok . #t) (value . v)) or ((ok . #f) (error . "text")).
(define (%fan-settled outcome)
  (if (eq? (car outcome) 'ok)
      (list (cons 'ok #t) (cons 'value (cdr outcome)))
      (list (cons 'ok #f) (cons 'error (%condition-text (cdr outcome))))))

;; `function` applied to each of `items` as the tasks of one fan-out: their host requests
;; (web reads and searches, MCP calls, model calls) are in flight together, at most the
;; session's `kernelHostConcurrency` at once, and the results come back in the items' order,
;; as does what each task prints. The first item in order whose call fails stops those after
;; it and its error is raised; settle: #t returns each item's outcome instead, ((ok . #t)
;; (value . v)) or ((ok . #f) (error . "text")).
(define/kw (par-map function items settle: [settle #f])
  (unless (procedure? function)
    (error 'par-map "the function must be a procedure" function))
  (unless (list? items)
    (error 'par-map "the items must be a list" items))
  (let ([outcomes (%fan-run (map (lambda (item) (lambda () (function item))) items) settle
                            "par-map")])
    (map (if settle %fan-settled cdr) outcomes)))

;; Each of `thunks` (procedures of no arguments) called as the tasks of one fan-out, as
;; `par-map` calls its function; their values as a list, in order. The first thunk in order
;; that fails stops those after it and its error is raised.
(define (par . thunks)
  (for-each
    (lambda (thunk)
      (unless (procedure? thunk)
        (error 'par "each task must be a procedure of no arguments" thunk)))
    thunks)
  (map cdr (%fan-run thunks #f "par")))

;; A `map` or `for-each` of a read-only host function over two or more items
;; (chez/prelude/lists.ss `%overlapped?`, scheduler/read_only.scm): one fan-out, its first
;; failure in order raised as the plain loop raises it.
(set! %overlap-map
  (lambda (function items)
    (map cdr (%fan-run (map (lambda (item) (lambda () (function item))) items) #f "map"))))
