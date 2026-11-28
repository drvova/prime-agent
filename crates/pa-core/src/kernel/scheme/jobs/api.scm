;; Background work with a handle, under one set of verbs: a background cell
;; ("cell"), a `bash` job ("bash"), a direct child ("child"), and a factory
;; run ("factory"). Each verb sends the request its kind's own function
;; always sent and returns that reply unchanged. Names starting with % are
;; internal.

(define %job-kinds (list "cell" "bash" "child" "factory"))

;; The kind of `handle`: #:kind when given; else the hash's own key (a cell's
;; state has 'cell, a bash result or job 'job, a spawn handle or child row
;; 'rlm_child_id, a run's reply 'run_id); a list is children; a bare id is
;; looked up as a background cell, then a bash job, then a factory run, and
;; anything else is a child's name or id.
(define (%job-kind who handle kind)
  (cond
    [kind
     (if (member kind %job-kinds)
         kind
         (error (string-append who ": #:kind is one of cell, bash, child, factory, not "
                               (to-string kind))))]
    [(hash? handle)
     (cond
       [(hash-contains? handle 'cell) "cell"]
       [(string? (hash-try-get handle 'job)) "bash"]
       [(hash-contains? handle 'rlm_child_id) "child"]
       [(hash-contains? handle 'run_id) "factory"]
       [else (error (string-append who ": the hash is no job's: it has none of 'cell, 'job,"
                                   " 'rlm_child_id, 'run_id"))])]
    [(list? handle) "child"]
    [(string? handle)
     (let ([id (trim handle)])
       (cond
         [(member id (map (lambda (row) (hash-ref row 'cell)) (%cell "list"))) "cell"]
         [(member id (map (lambda (row) (hash-ref row 'job)) (%native "bash-jobs" (hash)))) "bash"]
         [(%factory "has-run" (hash 'run_id id)) "factory"]
         [else "child"]))]
    [else
     (error (string-append who ": a job is a cell id, a bash job, a child (its name, id, handle"
                           " or row), or a factory run id, or a hash one of them returned"))]))

;; The id a cell or factory handle names.
(define (%job-id who handle key)
  (cond
    [(string? handle) (trim handle)]
    [(and (hash? handle) (string? (hash-try-get handle key))) (hash-ref handle key)]
    [else (error (string-append who ": expected an id or a hash with a '" (symbol->string key)))]))

;; Refuse an option that only one kind of job reads.
(define (%job-only who kind option value reader)
  (when (and value (not (equal? kind reader)))
    (error (string-append who ": " option " is for a " reader " job, not a " kind " job"))))

;; A bash operation's reply, its refusals worded for `who`.
(define (%job-bash who operation options)
  (let ([reply (%native-call operation options)])
    (if (hash-contains? reply 'error)
        (%native-raise
         (let ([reason (hash-ref reply 'error)]
               [prefix (string-append operation ": ")])
           (if (starts-with? reason prefix)
               (string-append who ": " (substring reason (string-length prefix) (string-length reason)))
               reason)))
        (%bash-settled (hash-ref reply 'value)))))

;; Collected rows of children: a list of rows for a list of handles, the row
;; for one handle. `timeout-ms` 0 does not wait.
(define (%job-children who handle timeout-ms)
  (let ([rows (hash-ref (%host-call "rlm.collect"
                                    (hash 'targets (map (lambda (target) (%child-selector who target))
                                                        (if (list? handle) handle (list handle)))
                                          'timeout_ms timeout-ms))
                        'results)])
    (cond
      [(list? handle) rows]
      [(pair? rows) (car rows)]
      [else (error (string-append who ": no direct child is " (%child-selector who handle)))])))

;; Where a job stands, without waiting: a cell's state, a bash job's
;; standing and output (#:tail lines), a child's collected row, a factory
;; run's status (its live graph with #:graph #t).
(define (job-status handle #:kind [kind #f] #:tail [tail #f] #:graph [graph #f])
  (let ([kind (%job-kind "job-status" handle kind)])
    (%job-only "job-status" kind "#:tail" tail "bash")
    (%job-only "job-status" kind "#:graph" graph "factory")
    (cond
      [(equal? kind "cell") (%cell "status" (%job-id "job-status" handle 'cell))]
      [(equal? kind "bash")
       (%job-bash "job-status" "bash-output"
                  (%options (hash 'job (%bash-job "job-status" handle)) 'lines tail))]
      [(equal? kind "child") (%job-children "job-status" handle 0)]
      [graph (%factory "graph" (hash 'ref (%job-id "job-status" handle 'run_id)))]
      [else (%factory "status" (hash 'run_id (%job-id "job-status" handle 'run_id)))])))

;; Wait up to `seconds` for a job: a bash job's window by default, 10 s
;; otherwise. A cell's state, a bash job's result or snapshot, a child's row
;; (rows for a list of children, once they settle or one waits on you), a
;; factory run's graph with `changed`. #:kind "message" takes no handle: it
;; waits up to #:timeout-ms (1 to 600000) for a family member's direct
;; message, #:sender and #:sender-role narrowing whose counts: {outcome,
;; messageId, senderName, senderRole, preview, blockedVia} with outcome
;; "message", "timeout", "cycle", or "no_sender".
(define (job-wait [handle #f] [seconds #f]
                  #:kind [kind #f]
                  #:timeout-ms [timeout-ms #f]
                  #:sender [sender #f]
                  #:sender-role [sender-role #f])
  (cond
    [(equal? kind "message")
     (when (or handle seconds)
       (%raise "job-wait: #:kind \"message\" takes no handle or seconds; bound it with #:timeout-ms"))
     (%host-call "agent_message.wait"
                 (%options (hash 'timeout_ms (%integer "job-wait" "#:timeout-ms" timeout-ms))
                           'sender sender
                           'sender_role sender-role))]
    [(or timeout-ms sender sender-role)
     (%raise "job-wait: #:timeout-ms, #:sender and #:sender-role are for #:kind \"message\"")]
    [(not handle) (%raise "job-wait: pass the job's handle, or #:kind \"message\"")]
    [else
     (unless (or (not seconds) (and (number? seconds) (>= seconds 0)))
       (error "job-wait: seconds must be a non-negative number"))
     (let ([kind (%job-kind "job-wait" handle kind)]
           [bounded (or seconds 10)])
       (cond
         [(equal? kind "cell") (%cell "wait" (%job-id "job-wait" handle 'cell) bounded)]
         [(equal? kind "bash")
          (%job-bash "job-wait" "bash-wait" (hash 'job (%bash-job "job-wait" handle) 'seconds seconds))]
         [(equal? kind "child")
          (%job-children "job-wait" handle (exact (round (* bounded 1000))))]
         [else
          (%factory "watch" (hash 'run_id (%job-id "job-wait" handle 'run_id) 'timeout bounded))]))]))

;; Stop a job: a cell is interrupted, a bash job's process group signalled
;; (#:signal, #:grace-ms), a child's turn aborted (deleted with #:delete #t),
;; a factory run's children cancelled (`factory-run #:resume` continues a
;; paused run).
(define (job-cancel handle
                    #:kind [kind #f]
                    #:signal [signal #f]
                    #:grace-ms [grace-ms #f]
                    #:delete [delete-child #f])
  (let ([kind (%job-kind "job-cancel" handle kind)])
    (%job-only "job-cancel" kind "#:signal" signal "bash")
    (%job-only "job-cancel" kind "#:grace-ms" grace-ms "bash")
    (%job-only "job-cancel" kind "#:delete" delete-child "child")
    (cond
      [(equal? kind "cell") (%cell "cancel" (%job-id "job-cancel" handle 'cell))]
      [(equal? kind "bash")
       (%job-bash "job-cancel" "bash-kill"
                  (%options (hash 'job (%bash-job "job-cancel" handle))
                            'signal signal 'grace-ms grace-ms))]
      [(equal? kind "child")
       (let ([target (%child-selector "job-cancel" handle)])
         (if delete-child
             (hash-ref (%host-call "rlm.delete_subagent" (hash 'target target)) 'subagent)
             (%host-call "rlm.abort" (hash 'target target))))]
      [else (%factory "stop" (hash 'run_id (%job-id "job-cancel" handle 'run_id)))])))

;; The jobs of one kind as their kind lists them, or every kind's under its
;; name: {cell, bash, child, factory}. #:persistent #t lists the bash
;; persistent shells.
(define (job-list #:kind [kind #f] #:persistent [persistent #f])
  (let ([kind (cond
                [persistent (%job-kind "job-list" #f (or kind "bash"))]
                [kind (%job-kind "job-list" #f kind)]
                [else #f])])
    (%job-only "job-list" kind "#:persistent" persistent "bash")
    (cond
      [(not kind)
       (hash 'cell (job-list #:kind "cell")
             'bash (job-list #:kind "bash")
             'child (job-list #:kind "child")
             'factory (job-list #:kind "factory"))]
      [(equal? kind "cell") (%cell "list")]
      [(equal? kind "bash")
       (%job-bash "job-list" (if persistent "bash-persistent-shells" "bash-jobs") (hash))]
      [(equal? kind "child")
       (hash-ref (%host-call "rlm.collect" (hash 'targets '() 'timeout_ms 0)) 'results)]
      [else (hash-ref (%factory "runs" (hash)) 'runs)])))
