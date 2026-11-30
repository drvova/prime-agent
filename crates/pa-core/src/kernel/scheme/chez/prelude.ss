;; The Steel compatibility runtime's prelude, evaluated in each Chez sandbox before its first
;; cell (src/kernel/scheme/chez/mod.rs). Phase 1 holds only the cell protocol and enough of
;; Steel's surface to prove the pipeline; the runtime proper (Steel's printer, error shapes,
;; keyword `define`, immutable hashes, the builtins) grows here.

;; The cell protocol. A translated cell is `(%cell-begin!)`, then each top-level form (an
;; expression as `(%cell-value! <form>)`), then `(%cell-result)`. Steel's result is the value of
;; the last form that was not void; `%cell-result` returns it rendered, as a UTF-8 bytevector
;; (which Chez writes as plain numbers, so the text crosses intact), or #f when there is none.
(define %cell-last '())

(define (%cell-begin!) (set! %cell-last '()))

(define (%cell-value! value)
  (unless (eq? value (void))
    (set! %cell-last (list value))))

;; How a result is shown. Steel's printer (`#true`, `#<hashmap {...}>`) replaces this.
(define (%render value)
  (call-with-string-output-port (lambda (port) (write value port))))

(define (%cell-result)
  (if (pair? %cell-last)
      (string->utf8 (%render (car %cell-last)))
      #f))

;; Steel's `displayln`: each argument displayed, then a newline.
(define (displayln . values)
  (for-each display values)
  (newline))
