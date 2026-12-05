;; builtins.ss: the rest of what the prelude defines for cells and the kernel: the clock the
;; kernel's `(clock)` reads, `time/sleep-ms`, a procedure's fixed arity for miniKanren, and
;; `force` and `call/cc` as Chez has them.
;;
;; `time/sleep-ms` waits in the host (`%host-sleep`, src/kernel/scheme/chez/mod.rs), which
;; returns early when the cell is stopped.

;; The time since the epoch in nanoseconds, read through Chez's `current-time` (which no cell
;; reaches: the kernel's `clock` reads it, src/kernel/scheme/language.scm).
(define (%now-nanoseconds)
  (let ([t (current-time)])
    (+ (* (time-second t) 1000000000) (time-nanosecond t))))

;; `time/sleep-ms` (src/kernel/scheme/limits.rs `sleep`): a count of milliseconds, waited out
;; in the host until the cell is stopped.
(define (time/sleep-ms ms)
  (unless (and (real? ms) (not (nan? ms)) (>= ms 0) (or (%isize? ms) (inexact? ms)))
    (%raise-type 'time/sleep-ms "~s is not a count of milliseconds" ms))
  ;; The host answers "stopped" when the cell was stopped during the wait: the cell then
  ;; spins until its engine slice ends it, as a stopped cell ends.
  (when (string=? (%host-sleep (%chez-number->string
                                 (if (exact? ms) ms (exact (floor (min ms 1e18))))))
                  "stopped")
    (let spin () (spin)))
  %void)

;; How many arguments procedure `f` takes when that number is fixed, else #f: the kernel's
;; miniKanren (logic/kanren.scm) makes one logic variable per parameter of the lambda it is
;; given.
(define (%procedure-fixed-arity f)
  (let ([mask (procedure-arity-mask f)])
    (and (> mask 0)
         (= (bitwise-and mask (- mask 1)) 0)
         (- (bitwise-length mask) 1))))

;; A promise of Chez's `delay` is a procedure.
(define (force promise)
  (if (procedure? promise) (promise) (%not-a 'force promise "promise")))

(define %chez-call/cc call/cc)
(define call/cc %chez-call/cc)
(define call-with-current-continuation call/cc)

(define exact-integer? (lambda (x) (and (integer? x) (exact? x))))
