;; The job functions the job-* verbs replaced (and `event-wait` and
;; `wait-until`, which `job-wait kind: "message"` and `job-wait until:`
;; replaced), kept callable for one release
;; as deprecated aliases (`deprecated/aliases.txt` lists each with its
;; replacement). Each keeps its own call form, contract and reply, and
;; prints its notice through `%deprecated` the first time a kernel calls it.
;; The next release deletes this file.

(define/kw (cell-status [id #f])
  (%deprecated "cell-status")
  (if id (%cell "status" id) (%cell "list")))

(define (cell-wait id seconds)
  (%deprecated "cell-wait")
  (%cell "wait" id seconds))

(define (cell-cancel id)
  (%deprecated "cell-cancel")
  (%cell "cancel" id))

(define/kw (bash-wait job [seconds #f])
  (%deprecated "bash-wait")
  (%bash-settled (%native "bash-wait" (%hash 'job (%bash-job "bash-wait" job) 'seconds seconds))))

(define/kw (bash-output job tail: [lines #f])
  (%deprecated "bash-output")
  (%bash-settled
   (%native "bash-output"
            (let ([named (%hash 'job (%bash-job "bash-output" job))])
              (if lines (%hash-insert named 'lines lines) named)))))

(define/kw (bash-kill job [options (%hash)])
  (%deprecated "bash-kill")
  (%native "bash-kill" (%field-set options 'job (%bash-job "bash-kill" job))))

(define/kw (bash-jobs persistent: [persistent #f])
  (%deprecated "bash-jobs")
  (%native (if persistent "bash-persistent-shells" "bash-jobs") (%hash)))

(define/kw (rlm-collect [targets '()] timeout-ms: [timeout-ms 0])
  (%deprecated "rlm-collect")
  (%field (%host-call "rlm.collect"
                      (%hash 'targets (map (lambda (target) (%child-selector "rlm-collect" target))
                                          (if (and (list? targets) (not (%object? targets)))
                                              targets
                                              (list targets)))
                            'timeout_ms (%integer "rlm-collect" "timeout-ms:" timeout-ms)))
          'results))

(define (rlm-delete target)
  (%deprecated "rlm-delete")
  (%field (%host-call "rlm.delete_subagent" (%hash 'target (%child-selector "rlm-delete" target)))
          'subagent))

(define (rlm-abort target)
  (%deprecated "rlm-abort")
  (%host-call "rlm.abort" (%hash 'target (%child-selector "rlm-abort" target))))

(define/kw (event-wait timeout-ms: [timeout-ms #f] sender: [sender #f] sender-role: [sender-role #f])
  (%deprecated "event-wait")
  (job-wait kind: "message" timeout-ms: timeout-ms sender: sender sender-role: sender-role))

;; `timeout:` was in seconds; `job-wait until:` bounds the wait in ms.
(define/kw (wait-until check timeout: [timeout 60] every: [every 1] label: [label #f])
  (%deprecated "wait-until")
  (job-wait until: check
            timeout-ms: (if (number? timeout) (* timeout 1000) timeout)
            every: every
            label: label))
